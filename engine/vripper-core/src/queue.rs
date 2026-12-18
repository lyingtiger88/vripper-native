//! Bounded asynchronous download queue with per-host and global concurrency.

use crate::hosts::HostId;
use crate::pipeline::{CompletedImage, HostPipeline, PipelineError};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use thiserror::Error;
use tokio::sync::{broadcast, mpsc, oneshot};
use tokio::task::{AbortHandle, JoinSet};

static NEXT_JOB_ID: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub struct QueueSettings {
    /// Zero means the reference fallback pool size of 24.
    pub max_global_concurrent: usize,
    /// Reference validation range is 1..=4.
    pub max_per_host_concurrent: usize,
}

impl Default for QueueSettings {
    fn default() -> Self {
        Self {
            max_global_concurrent: 0,
            max_per_host_concurrent: 2,
        }
    }
}

impl QueueSettings {
    pub fn global_limit(self) -> usize {
        if self.max_global_concurrent == 0 {
            24
        } else {
            self.max_global_concurrent.min(24)
        }
    }

    pub fn per_host_limit(self) -> usize {
        self.max_per_host_concurrent.clamp(1, 4)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QueueJob {
    pub id: u64,
    pub host: HostId,
    pub source_url: String,
    pub thumbnail_url: String,
    pub image_index_zero_based: usize,
    pub force_order: bool,
    pub destination_directory: std::path::PathBuf,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum QueueStatus {
    Pending,
    Running,
    Finished,
    Error,
    Stopped,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QueueMove {
    Top,
    Up,
    Down,
    Bottom,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QueueItemSnapshot {
    pub id: u64,
    pub host: HostId,
    pub status: QueueStatus,
    pub queue_rank: Option<usize>,
    pub filename: Option<String>,
    pub destination_path: Option<String>,
    pub bytes_written: u64,
    pub expected_bytes: Option<u64>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct QueueSnapshot {
    pub running: usize,
    pub pending: usize,
    pub remaining: usize,
    pub completed: usize,
    pub errors: usize,
    pub items: Vec<QueueItemSnapshot>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum QueueEventKind {
    Added,
    Started,
    Finished,
    Failed,
    Stopped,
    Reordered,
    Cleared,
    Progress,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct QueueEvent {
    pub kind: QueueEventKind,
    pub item: Option<QueueItemSnapshot>,
    pub snapshot: QueueSnapshot,
}

#[derive(Debug, Error)]
pub enum QueueError {
    #[error("download queue is no longer running")]
    Closed,
    #[error("queue persistence failed: {0}")]
    Persistence(String),
    #[error("queue response channel closed")]
    ResponseClosed,
}

#[derive(Default, Serialize, Deserialize)]
struct QueueJournal {
    jobs: HashMap<u64, QueueJob>,
    items: HashMap<u64, QueueItemSnapshot>,
    #[serde(default)]
    legacy_image_ids: std::collections::HashSet<i64>,
}

struct QueueStore {
    connection: rusqlite::Connection,
}

impl QueueStore {
    fn open(path: &std::path::Path) -> Result<(Self, QueueJournal), QueueError> {
        use rusqlite::OptionalExtension;
        let connection = rusqlite::Connection::open(path).map_err(persistence_error)?;
        connection.busy_timeout(std::time::Duration::from_secs(5)).map_err(persistence_error)?;
        connection.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; CREATE TABLE IF NOT EXISTS NATIVE_QUEUE (ID INTEGER PRIMARY KEY CHECK(ID=1), DATA TEXT NOT NULL)").map_err(persistence_error)?;
        let data: Option<String> = connection.query_row("SELECT DATA FROM NATIVE_QUEUE WHERE ID=1", [], |row| row.get(0)).optional().map_err(persistence_error)?;
        let journal = match data {
            Some(data) => serde_json::from_str(&data).map_err(persistence_error)?,
            None => QueueJournal::default(),
        };
        Ok((Self { connection }, journal))
    }

    fn save(&self, jobs: &HashMap<u64, QueueJob>, items: &HashMap<u64, QueueItemSnapshot>, legacy_image_ids: &std::collections::HashSet<i64>) -> Result<(), QueueError> {
        let data = serde_json::to_string(&serde_json::json!({"jobs": jobs, "items": items, "legacy_image_ids": legacy_image_ids})).map_err(persistence_error)?;
        self.connection.execute("INSERT INTO NATIVE_QUEUE(ID, DATA) VALUES(1, ?1) ON CONFLICT(ID) DO UPDATE SET DATA=excluded.DATA", [data]).map_err(persistence_error)?;
        Ok(())
    }
}

fn persistence_error(error: impl std::fmt::Display) -> QueueError {
    QueueError::Persistence(error.to_string())
}

impl QueueJournal {
    fn recover(&mut self) {
        // No automatic overwrite after a crash. Preserve unfinished jobs for explicit retry.
        // Also revalidate old FINISHED entries: a previous app version could have
        // trusted Java's status flag without checking the actual destination file.
        for item in self.items.values_mut() {
            if matches!(item.status, QueueStatus::Pending | QueueStatus::Running) {
                item.status = QueueStatus::Stopped;
                item.queue_rank = None;
                item.error = Some("Interrupted by application shutdown; retry explicitly".into());
            } else if item.status == QueueStatus::Finished {
                let valid_file = item.destination_path.as_deref()
                    .and_then(|path| std::fs::metadata(path).ok())
                    .is_some_and(|metadata| {
                        let actual = metadata.len();
                        actual > 0
                            && if let Some(expected) = item.expected_bytes.filter(|value| *value > 0) {
                                actual == expected
                            } else if item.bytes_written > 0 {
                                actual == item.bytes_written
                            } else {
                                true
                            }
                    });
                if !valid_file {
                    item.status = QueueStatus::Stopped;
                    item.queue_rank = None;
                    item.error = Some("Previously marked finished, but the destination file is missing or incomplete; retry explicitly".into());
                }
            }
        }
        if let Some(max) = self.items.keys().chain(self.jobs.keys()).max() {
            NEXT_JOB_ID.fetch_max(max.saturating_add(1), Ordering::Relaxed);
        }
    }
}

struct RunningJob {
    host: HostId,
    abort: AbortHandle,
}

enum Command {
    Add(QueueJob, oneshot::Sender<Result<u64, QueueError>>),
    Import(Vec<crate::database::LegacyQueueEntry>, oneshot::Sender<Result<usize, QueueError>>),
    Retry(u64, oneshot::Sender<bool>),
    Stop(u64, oneshot::Sender<bool>),
    StopAll,
    Move(u64, QueueMove, oneshot::Sender<bool>),
    ClearFinished,
    Snapshot(oneshot::Sender<QueueSnapshot>),
    Shutdown(oneshot::Sender<()>),
    Progress(u64, u64, Option<u64>),
}

#[derive(Clone)]
pub struct QueueManager {
    commands: mpsc::Sender<Command>,
    events: broadcast::Sender<QueueEvent>,
}

impl QueueManager {
    pub fn new(pipeline: HostPipeline, settings: QueueSettings) -> Self {
        let (commands, receiver) = mpsc::channel(128);
        let (events, _) = broadcast::channel(256);
        tokio::spawn(run_queue(pipeline, settings, receiver, commands.clone(), events.clone(), None, QueueJournal::default()));
        Self { commands, events }
    }

    pub fn persistent(pipeline: HostPipeline, settings: QueueSettings, path: &std::path::Path) -> Result<Self, QueueError> {
        let (store, mut journal) = QueueStore::open(path)?;
        journal.recover();
        store.save(&journal.jobs, &journal.items, &journal.legacy_image_ids)?;
        let (commands, receiver) = mpsc::channel(128);
        let (events, _) = broadcast::channel(256);
        tokio::spawn(run_queue(pipeline, settings, receiver, commands.clone(), events.clone(), Some(store), journal));
        Ok(Self { commands, events })
    }

    pub fn subscribe(&self) -> broadcast::Receiver<QueueEvent> {
        self.events.subscribe()
    }

    pub async fn add(&self, mut job: QueueJob) -> Result<u64, QueueError> {
        let id = NEXT_JOB_ID.fetch_add(1, Ordering::Relaxed);
        job.id = id;
        let (reply, response) = oneshot::channel();
        self.commands
            .send(Command::Add(job, reply))
            .await
            .map_err(|_| QueueError::Closed)?;
        response.await.map_err(|_| QueueError::ResponseClosed)?
    }

    pub async fn import_legacy(&self, entries: Vec<crate::database::LegacyQueueEntry>) -> Result<usize, QueueError> {
        let (reply, response) = oneshot::channel();
        self.commands.send(Command::Import(entries, reply)).await.map_err(|_| QueueError::Closed)?;
        response.await.map_err(|_| QueueError::ResponseClosed)?
    }

    pub async fn retry(&self, id: u64) -> Result<bool, QueueError> {
        let (reply, response) = oneshot::channel();
        self.commands.send(Command::Retry(id, reply)).await.map_err(|_| QueueError::Closed)?;
        response.await.map_err(|_| QueueError::ResponseClosed)
    }

    pub async fn stop(&self, id: u64) -> Result<bool, QueueError> {
        let (reply, response) = oneshot::channel();
        self.commands
            .send(Command::Stop(id, reply))
            .await
            .map_err(|_| QueueError::Closed)?;
        response.await.map_err(|_| QueueError::ResponseClosed)
    }

    pub async fn stop_all(&self) -> Result<(), QueueError> {
        self.commands
            .send(Command::StopAll)
            .await
            .map_err(|_| QueueError::Closed)
    }

    pub async fn move_job(&self, id: u64, movement: QueueMove) -> Result<bool, QueueError> {
        let (reply, response) = oneshot::channel();
        self.commands
            .send(Command::Move(id, movement, reply))
            .await
            .map_err(|_| QueueError::Closed)?;
        response.await.map_err(|_| QueueError::ResponseClosed)
    }

    pub async fn clear_finished(&self) -> Result<(), QueueError> {
        self.commands
            .send(Command::ClearFinished)
            .await
            .map_err(|_| QueueError::Closed)
    }

    pub async fn snapshot(&self) -> Result<QueueSnapshot, QueueError> {
        let (reply, response) = oneshot::channel();
        self.commands
            .send(Command::Snapshot(reply))
            .await
            .map_err(|_| QueueError::Closed)?;
        response.await.map_err(|_| QueueError::ResponseClosed)
    }

    pub async fn shutdown(&self) -> Result<(), QueueError> {
        let (reply, response) = oneshot::channel();
        self.commands.send(Command::Shutdown(reply)).await.map_err(|_| QueueError::Closed)?;
        response.await.map_err(|_| QueueError::ResponseClosed)
    }
}

async fn run_queue(
    pipeline: HostPipeline,
    settings: QueueSettings,
    mut commands: mpsc::Receiver<Command>,
    progress_sender: mpsc::Sender<Command>,
    events: broadcast::Sender<QueueEvent>,
    store: Option<QueueStore>,
    journal: QueueJournal,
) {
    let mut jobs = journal.jobs;
    let mut pending = VecDeque::<QueueJob>::new();
    let mut running = HashMap::<u64, RunningJob>::new();
    let mut items = journal.items;
    let mut legacy_image_ids = journal.legacy_image_ids;
    let mut workers = JoinSet::<(u64, Result<CompletedImage, PipelineError>)>::new();
    let scheduler = QueueScheduler {
        pipeline: &pipeline,
        global_limit: settings.global_limit(),
        per_host_limit: settings.per_host_limit(),
        progress_sender: &progress_sender,
    };

    loop {
        if let Some(store) = &store {
            if store.save(&jobs, &items, &legacy_image_ids).is_err() { break; }
        }
        scheduler.schedule_pending(
            &mut pending,
            &mut running,
            &mut items,
            &mut workers,
            &events,
        );

        if let Some(store) = &store {
            if store.save(&jobs, &items, &legacy_image_ids).is_err() { break; }
        }
        tokio::select! {
            command = commands.recv() => {
                let Some(command) = command else { break; };
                match command {
                    Command::Add(job, reply) => {
                        if let Some(existing_id) = jobs.iter().find_map(|(id, existing)| {
                            (existing.source_url == job.source_url
                                && existing.destination_directory == job.destination_directory
                                && existing.image_index_zero_based == job.image_index_zero_based
                                && existing.host == job.host).then_some(*id)
                        }) {
                            let _ = reply.send(Ok(existing_id));
                            continue;
                        }
                        let id = job.id;
                        items.insert(id, QueueItemSnapshot {
                            id,
                            host: job.host,
                            status: QueueStatus::Pending,
                            queue_rank: Some(pending.len() + 1),
                            filename: None,
                            destination_path: None,
                            bytes_written: 0,
                            expected_bytes: None,
                            error: None,
                        });
                        jobs.insert(id, job.clone());
                        if let Some(store) = &store {
                            if let Err(error) = store.save(&jobs, &items, &legacy_image_ids) {
                                jobs.remove(&id);
                                items.remove(&id);
                                let _ = reply.send(Err(error));
                                continue;
                            }
                        }
                        pending.push_back(job);
                        let _ = reply.send(Ok(id));
                        publish(&events, QueueEventKind::Added, items.get(&id).cloned(), &pending, &running, &items);
                    }
                    Command::Import(entries, reply) => {
                        let mut inserted = Vec::<(u64, i64)>::new();
                        let mut new_legacy_markers = Vec::<i64>::new();
                        for entry in entries {
                            if legacy_image_ids.contains(&entry.image_id) {
                                continue;
                            }
                            if jobs.values().any(|job| job.source_url == entry.job.source_url
                                && job.destination_directory == entry.job.destination_directory
                                && job.image_index_zero_based == entry.job.image_index_zero_based) {
                                legacy_image_ids.insert(entry.image_id);
                                new_legacy_markers.push(entry.image_id);
                                continue;
                            }
                            let id = NEXT_JOB_ID.fetch_add(1, Ordering::Relaxed);
                            let mut job = entry.job;
                            job.id = id;
                            items.insert(id, QueueItemSnapshot {
                                id, host: job.host, status: entry.status, queue_rank: None,
                                filename: entry.filename, destination_path: entry.destination_path,
                                bytes_written: entry.bytes_written, expected_bytes: entry.expected_bytes,
                                error: (entry.status == QueueStatus::Stopped).then(|| "Imported from Java as incomplete or stopped; verify the destination file and retry explicitly".to_owned()),
                            });
                            jobs.insert(id, job);
                            inserted.push((id, entry.image_id));
                            legacy_image_ids.insert(entry.image_id);
                            new_legacy_markers.push(entry.image_id);
                        }
                        if let Some(store) = &store {
                            if let Err(error) = store.save(&jobs, &items, &legacy_image_ids) {
                                for (id, _) in inserted.iter() {
                                    jobs.remove(id);
                                    items.remove(id);
                                }
                                for image_id in new_legacy_markers {
                                    legacy_image_ids.remove(&image_id);
                                }
                                let _ = reply.send(Err(error));
                                continue;
                            }
                        }
                        let _ = reply.send(Ok(inserted.len()));
                        publish(&events, QueueEventKind::Added, None, &pending, &running, &items);
                    }
                    Command::Retry(id, reply) => {
                        let retry = items.get(&id).is_some_and(|item| matches!(item.status, QueueStatus::Stopped | QueueStatus::Error));
                        if retry {
                            if let Some(job) = jobs.get(&id) {
                                if let Some(item) = items.get_mut(&id) {
                                    item.status = QueueStatus::Pending;
                                    item.error = None;
                                    item.filename = None;
                                    item.destination_path = None;
                                    item.bytes_written = 0;
                                    item.expected_bytes = None;
                                    item.queue_rank = Some(pending.len() + 1);
                                }
                                pending.push_back(job.clone());
                                publish(&events, QueueEventKind::Added, items.get(&id).cloned(), &pending, &running, &items);
                                let _ = reply.send(true);
                                continue;
                            }
                        }
                        let _ = reply.send(false);
                    }
                    Command::Stop(id, reply) => {
                        let mut stopped = false;
                        if let Some(position) = pending.iter().position(|job| job.id == id) {
                            pending.remove(position);
                            stopped = true;
                        }
                        if let Some(active) = running.remove(&id) {
                            active.abort.abort();
                            stopped = true;
                        }
                        if stopped {
                            if let Some(item) = items.get_mut(&id) {
                                item.status = QueueStatus::Stopped;
                                item.queue_rank = None;
                            }
                            publish(&events, QueueEventKind::Stopped, items.get(&id).cloned(), &pending, &running, &items);
                        }
                        let _ = reply.send(stopped);
                    }
                    Command::StopAll => {
                        for job in pending.drain(..) {
                            if let Some(item) = items.get_mut(&job.id) {
                                item.status = QueueStatus::Stopped;
                                item.queue_rank = None;
                            }
                        }
                        for (id, active) in running.drain() {
                            active.abort.abort();
                            if let Some(item) = items.get_mut(&id) {
                                item.status = QueueStatus::Stopped;
                                item.queue_rank = None;
                            }
                        }
                        publish(&events, QueueEventKind::Stopped, None, &pending, &running, &items);
                    }
                    Command::Move(id, movement, reply) => {
                        let moved = move_pending(&mut pending, id, movement);
                        if moved {
                            update_pending_ranks(&pending, &mut items);
                            publish(&events, QueueEventKind::Reordered, items.get(&id).cloned(), &pending, &running, &items);
                        }
                        let _ = reply.send(moved);
                    }
                    Command::ClearFinished => {
                        items.retain(|_, item| item.status != QueueStatus::Finished);
                        jobs.retain(|id, _| items.contains_key(id));
                        publish(&events, QueueEventKind::Cleared, None, &pending, &running, &items);
                    }
                    Command::Progress(id, bytes_written, expected_bytes) => {
                        if let Some(item) = items.get_mut(&id) {
                            if item.status == QueueStatus::Running {
                                item.bytes_written = bytes_written;
                                item.expected_bytes = expected_bytes;
                                publish(&events, QueueEventKind::Progress, Some(item.clone()), &pending, &running, &items);
                            }
                        }
                    }
                    Command::Snapshot(reply) => {
                        let _ = reply.send(make_snapshot(&pending, &running, &items));
                    }
                    Command::Shutdown(reply) => {
                        workers.abort_all();
                        while workers.join_next().await.is_some() {}
                        if let Some(store) = &store {
                            if store.save(&jobs, &items, &legacy_image_ids).is_err() { break; }
                        }
                        drop(store);
                        let _ = reply.send(());
                        return;
                    }
                }
            }
            completed = workers.join_next(), if !workers.is_empty() => {
                if let Some(result) = completed {
                    match result {
                        Ok((id, Ok(download))) => {
                            running.remove(&id);
                            if let Some(item) = items.get_mut(&id) {
                                item.status = if download.complete { QueueStatus::Finished } else { QueueStatus::Error };
                                item.filename = Some(download.filename);
                                item.destination_path = Some(download.path.to_string_lossy().into_owned());
                                item.bytes_written = download.bytes_written;
                                item.expected_bytes = download.expected_bytes;
                                if !download.complete {
                                    item.error = Some("downloaded byte count did not match the expected size".into());
                                }
                            }
                            let kind = if items.get(&id).map(|item| item.status) == Some(QueueStatus::Finished) {
                                QueueEventKind::Finished
                            } else {
                                QueueEventKind::Failed
                            };
                            publish(&events, kind, items.get(&id).cloned(), &pending, &running, &items);
                        }
                        Ok((id, Err(error))) => {
                            running.remove(&id);
                            if let Some(item) = items.get_mut(&id) {
                                item.status = QueueStatus::Error;
                                item.error = Some(error.to_string());
                            }
                            publish(&events, QueueEventKind::Failed, items.get(&id).cloned(), &pending, &running, &items);
                        }
                        Err(error) => {
                            let task_id = error.id();
                            if let Some(id) = running.iter().find_map(|(id, active)| {
                                (active.abort.id() == task_id).then_some(*id)
                            }) {
                                running.remove(&id);
                                if let Some(item) = items.get_mut(&id) {
                                    item.status = QueueStatus::Error;
                                    item.error = Some("download worker terminated unexpectedly".into());
                                }
                                publish(&events, QueueEventKind::Failed, items.get(&id).cloned(), &pending, &running, &items);
                            }
                        }
                    }
                }
            }
        }
    }
}

struct QueueScheduler<'a> {
    pipeline: &'a HostPipeline,
    global_limit: usize,
    per_host_limit: usize,
    progress_sender: &'a mpsc::Sender<Command>,
}

impl QueueScheduler<'_> {
    fn schedule_pending(
        &self,
        pending: &mut VecDeque<QueueJob>,
        running: &mut HashMap<u64, RunningJob>,
        items: &mut HashMap<u64, QueueItemSnapshot>,
        workers: &mut JoinSet<(u64, Result<CompletedImage, PipelineError>)>,
        events: &broadcast::Sender<QueueEvent>,
    ) {
        while running.len() < self.global_limit {
            let mut host_counts = HashMap::<HostId, usize>::new();
            for active in running.values() {
                *host_counts.entry(active.host).or_default() += 1;
            }
            let Some(position) = pending
                .iter()
                .position(|job| host_counts.get(&job.host).copied().unwrap_or(0) < self.per_host_limit)
            else {
                break;
            };
            let Some(job) = pending.remove(position) else {
                break;
            };
    
            if let Some(item) = items.get_mut(&job.id) {
                item.status = QueueStatus::Running;
                item.queue_rank = None;
            }
            let id = job.id;
            let host = job.host;
            let worker_pipeline = self.pipeline.clone();
            let worker_job = job.clone();
            let progress_sender = self.progress_sender.clone();
            let abort = workers.spawn(async move {
                let progress_id = worker_job.id;
                let result = worker_pipeline
                    .download_image(
                        worker_job.host,
                        &worker_job.source_url,
                        &worker_job.thumbnail_url,
                        worker_job.image_index_zero_based,
                        worker_job.force_order,
                        &worker_job.destination_directory,
                        move |bytes, expected| {
                            let _ = progress_sender.try_send(Command::Progress(progress_id, bytes, expected));
                        },
                    )
                    .await;
                (worker_job.id, result)
            });
            running.insert(id, RunningJob { host, abort });
            update_pending_ranks(pending, items);
            publish(events, QueueEventKind::Started, items.get(&id).cloned(), pending, running, items);
        }
    }
}

fn move_pending(pending: &mut VecDeque<QueueJob>, id: u64, movement: QueueMove) -> bool {
    let Some(index) = pending.iter().position(|job| job.id == id) else {
        return false;
    };
    let job = pending.remove(index).expect("position was found");
    let destination = match movement {
        QueueMove::Top => 0,
        QueueMove::Up => index.saturating_sub(1),
        QueueMove::Down => (index + 1).min(pending.len()),
        QueueMove::Bottom => pending.len(),
    };
    pending.insert(destination, job);
    true
}

fn update_pending_ranks(
    pending: &VecDeque<QueueJob>,
    items: &mut HashMap<u64, QueueItemSnapshot>,
) {
    for (index, job) in pending.iter().enumerate() {
        if let Some(item) = items.get_mut(&job.id) {
            item.queue_rank = Some(index + 1);
        }
    }
}

fn make_snapshot(
    pending: &VecDeque<QueueJob>,
    running: &HashMap<u64, RunningJob>,
    items: &HashMap<u64, QueueItemSnapshot>,
) -> QueueSnapshot {
    let mut ordered = Vec::new();
    for job in pending {
        if let Some(item) = items.get(&job.id) {
            let mut item = item.clone();
            item.queue_rank = Some(ordered.len() + 1);
            ordered.push(item);
        }
    }
    let mut running_ids: Vec<_> = running.keys().copied().collect();
    running_ids.sort_unstable();
    for id in running_ids {
        if let Some(item) = items.get(&id) {
            ordered.push(item.clone());
        }
    }
    let mut completed: Vec<_> = items
        .values()
        .filter(|item| {
            !matches!(
                item.status,
                QueueStatus::Pending | QueueStatus::Running
            )
        })
        .cloned()
        .collect();
    completed.sort_by_key(|item| item.id);
    ordered.extend(completed);

    let completed_count = items
        .values()
        .filter(|item| item.status == QueueStatus::Finished)
        .count();
    let error_count = items
        .values()
        .filter(|item| item.status == QueueStatus::Error)
        .count();
    QueueSnapshot {
        running: running.len(),
        pending: pending.len(),
        remaining: pending.len() + running.len(),
        completed: completed_count,
        errors: error_count,
        items: ordered,
    }
}

// Event notifications are deltas. Sending a full queue snapshot with every
// progress event makes large imported databases expensive to serialize and
// decode repeatedly in the UI. Full item lists are fetched only on demand.
fn make_event_snapshot(
    pending: &VecDeque<QueueJob>,
    running: &HashMap<u64, RunningJob>,
    items: &HashMap<u64, QueueItemSnapshot>,
) -> QueueSnapshot {
    QueueSnapshot {
        running: running.len(),
        pending: pending.len(),
        remaining: pending.len() + running.len(),
        completed: items.values().filter(|item| item.status == QueueStatus::Finished).count(),
        errors: items.values().filter(|item| item.status == QueueStatus::Error).count(),
        items: Vec::new(),
    }
}

fn publish(
    events: &broadcast::Sender<QueueEvent>,
    kind: QueueEventKind,
    item: Option<QueueItemSnapshot>,
    pending: &VecDeque<QueueJob>,
    running: &HashMap<u64, RunningJob>,
    items: &HashMap<u64, QueueItemSnapshot>,
) {
    let _ = events.send(QueueEvent {
        kind,
        item,
        snapshot: make_event_snapshot(pending, running, items),
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::network::NetworkConfig;

    #[test]
    fn recover_revalidates_finished_files() {
        let temp = tempfile::tempdir().unwrap();
        let valid_path = temp.path().join("complete.jpg");
        std::fs::write(&valid_path, b"1234").unwrap();
        let mut journal = QueueJournal::default();
        journal.items.insert(1, QueueItemSnapshot {
            id: 1,
            host: HostId::DPicMe,
            status: QueueStatus::Finished,
            queue_rank: None,
            filename: Some("complete.jpg".into()),
            destination_path: Some(valid_path.to_string_lossy().into_owned()),
            bytes_written: 4,
            expected_bytes: Some(4),
            error: None,
        });
        journal.items.insert(2, QueueItemSnapshot {
            id: 2,
            host: HostId::DPicMe,
            status: QueueStatus::Finished,
            queue_rank: None,
            filename: Some("missing.jpg".into()),
            destination_path: Some(temp.path().join("missing.jpg").to_string_lossy().into_owned()),
            bytes_written: 4,
            expected_bytes: Some(4),
            error: None,
        });
        journal.recover();
        assert_eq!(journal.items[&1].status, QueueStatus::Finished);
        assert_eq!(journal.items[&2].status, QueueStatus::Stopped);
        assert!(journal.items[&2].error.as_deref().unwrap().contains("missing or incomplete"));
    }

    #[test]
    fn journal_restores_finished_and_interrupted_jobs() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("queue.db");
        let (store, mut journal) = QueueStore::open(&path).unwrap();
        for (id, status) in [(10, QueueStatus::Running), (11, QueueStatus::Finished)] {
            journal.items.insert(id, QueueItemSnapshot { id, host: HostId::DPicMe, status, queue_rank: None, filename: None, destination_path: None, bytes_written: 0, expected_bytes: None, error: None });
        }
        journal.legacy_image_ids.insert(1011);
        store.save(&journal.jobs, &journal.items, &journal.legacy_image_ids).unwrap();
        drop(store);
        let (_, mut restored) = QueueStore::open(&path).unwrap();
        restored.recover();
        assert_eq!(restored.items[&10].status, QueueStatus::Stopped);
        assert_eq!(restored.items[&11].status, QueueStatus::Finished);
        assert!(restored.legacy_image_ids.contains(&1011));
    }

    #[test]
    fn queue_store_round_trips_job_payload_and_finished_state() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("queue-roundtrip.db");
        let (store, journal) = QueueStore::open(&path).unwrap();
        let job = QueueJob {
            id: 42,
            host: HostId::DPicMe,
            source_url: "https://example.invalid/image.jpg".into(),
            thumbnail_url: "https://example.invalid/thumb.jpg".into(),
            image_index_zero_based: 3,
            force_order: true,
            destination_directory: temp.path().join("downloads"),
        };
        let jobs = HashMap::from([(42, job)]);
        let items = HashMap::from([(42, QueueItemSnapshot {
            id: 42,
            host: HostId::DPicMe,
            status: QueueStatus::Finished,
            queue_rank: None,
            filename: Some("image.jpg".into()),
            destination_path: Some(temp.path().join("downloads/image.jpg").to_string_lossy().into_owned()),
            bytes_written: 4096,
            expected_bytes: Some(4096),
            error: None,
        })]);
        store.save(&jobs, &items, &journal.legacy_image_ids).unwrap();
        drop(store);

        let (_, restored) = QueueStore::open(&path).unwrap();
        assert_eq!(restored.jobs[&42].source_url, "https://example.invalid/image.jpg");
        assert_eq!(restored.jobs[&42].image_index_zero_based, 3);
        assert_eq!(restored.items[&42].status, QueueStatus::Finished);
        assert_eq!(restored.items[&42].bytes_written, 4096);
        assert_eq!(restored.items[&42].filename.as_deref(), Some("image.jpg"));
    }

    #[test]
    fn zero_global_limit_uses_reference_pool_fallback() {
        assert_eq!(QueueSettings::default().global_limit(), 24);
        assert_eq!(QueueSettings { max_global_concurrent: 7, max_per_host_concurrent: 2 }.global_limit(), 7);
    }

    #[test]
    fn per_host_limit_is_clamped_to_reference_range() {
        assert_eq!(QueueSettings { max_global_concurrent: 2, max_per_host_concurrent: 0 }.per_host_limit(), 1);
        assert_eq!(QueueSettings { max_global_concurrent: 2, max_per_host_concurrent: 8 }.per_host_limit(), 4);
    }


    #[test]
    fn moves_pending_jobs_to_top_and_bottom() {
        let mut pending = VecDeque::from(vec![
            QueueJob { id: 1, host: HostId::DPicMe, source_url: String::new(), thumbnail_url: String::new(), image_index_zero_based: 0, force_order: false, destination_directory: std::path::PathBuf::new() },
            QueueJob { id: 2, host: HostId::DPicMe, source_url: String::new(), thumbnail_url: String::new(), image_index_zero_based: 0, force_order: false, destination_directory: std::path::PathBuf::new() },
            QueueJob { id: 3, host: HostId::DPicMe, source_url: String::new(), thumbnail_url: String::new(), image_index_zero_based: 0, force_order: false, destination_directory: std::path::PathBuf::new() },
        ]);
        assert!(move_pending(&mut pending, 3, QueueMove::Top));
        assert_eq!(pending.iter().map(|job| job.id).collect::<Vec<_>>(), vec![3, 1, 2]);
        assert!(move_pending(&mut pending, 3, QueueMove::Bottom));
        assert_eq!(pending.iter().map(|job| job.id).collect::<Vec<_>>(), vec![1, 2, 3]);
    }

    #[tokio::test]
    async fn queue_runs_a_job_through_the_download_pipeline() {
        use std::time::Duration;
        use wiremock::matchers::{method, path};
        use wiremock::{Mock, MockServer, ResponseTemplate};

        let server = MockServer::start().await;
        Mock::given(method("HEAD"))
            .and(path("/queued.jpg"))
            .respond_with(
                ResponseTemplate::new(200)
                    .insert_header("content-type", "image/jpeg")
                    .insert_header("content-length", "4"),
            )
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/queued.jpg"))
            .respond_with(
                ResponseTemplate::new(200)
                    .insert_header("content-type", "image/jpeg")
                    .insert_header("content-length", "4")
                    .set_body_bytes(vec![0xFF, 0xD8, 0xFF, 0xD9]),
            )
            .mount(&server)
            .await;

        let temp = tempfile::tempdir().unwrap();
        let client = reqwest::Client::builder().no_proxy().build().unwrap();
        let queue_path = temp.path().join("queue.db");
        let pipeline = HostPipeline::from_transport(
            crate::transport::HttpTransport::from_client(client),
            temp.path().join("temp"),
            false,
        );
        let queue = QueueManager::persistent(pipeline, QueueSettings::default(), &queue_path).unwrap();
        let mut progress_events = queue.subscribe();
        let id = queue
            .add(QueueJob {
                id: 0,
                host: HostId::DPicMe,
                source_url: format!("{}/queued.jpg", server.uri()),
                thumbnail_url: String::new(),
                image_index_zero_based: 0,
                force_order: false,
                destination_directory: temp.path().join("downloads"),
            })
            .await
            .unwrap();

        let snapshot = tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let snapshot = queue.snapshot().await.unwrap();
                if snapshot.items.iter().any(|item| {
                    item.id == id
                        && matches!(item.status, QueueStatus::Finished | QueueStatus::Error)
                }) {
                    break snapshot;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();

        let item = snapshot.items.iter().find(|item| item.id == id).unwrap();
        assert_eq!(item.status, QueueStatus::Finished);
        assert_eq!(item.filename.as_deref(), Some("queued.JPG"));
        let saw_live_progress = std::iter::from_fn(|| progress_events.try_recv().ok()).any(|event| {
            event.kind == QueueEventKind::Progress
                && event.item.as_ref().is_some_and(|progress| progress.id == id && progress.bytes_written > 0)
        });
        assert!(saw_live_progress, "queue must publish live byte progress before completion");
        queue.shutdown().await.unwrap();

        let restored_pipeline = HostPipeline::from_transport(
            crate::transport::HttpTransport::from_client(reqwest::Client::builder().no_proxy().build().unwrap()),
            temp.path().join("temp"),
            false,
        );
        let restored = QueueManager::persistent(restored_pipeline, QueueSettings::default(), &queue_path).unwrap();
        let restored_snapshot = restored.snapshot().await.unwrap();
        let restored_item = restored_snapshot.items.iter().find(|item| item.id == id).unwrap();
        assert_eq!(restored_item.status, QueueStatus::Finished);
        assert_eq!(restored_item.filename.as_deref(), Some("queued.JPG"));
        assert_eq!(restored_item.destination_path, item.destination_path);
        restored.shutdown().await.unwrap();
    }


    #[tokio::test]
    async fn duplicate_add_returns_existing_job_without_queueing_twice() {
        let temp = tempfile::tempdir().unwrap();
        let pipeline = HostPipeline::new(
            &NetworkConfig::default(), None, None, temp.path(), false,
        ).unwrap();
        let queue = QueueManager::new(pipeline, QueueSettings::default());
        let job = QueueJob {
            id: 0, host: HostId::DPicMe,
            source_url: "https://dpic.me/duplicate.jpg".into(),
            thumbnail_url: String::new(), image_index_zero_based: 0,
            force_order: false, destination_directory: temp.path().join("downloads"),
        };
        let first = queue.add(job.clone()).await.unwrap();
        let second = queue.add(job).await.unwrap();
        assert_eq!(first, second);
        let snapshot = queue.snapshot().await.unwrap();
        assert_eq!(snapshot.items.len(), 1);
        queue.shutdown().await.unwrap();
    }


    #[tokio::test]
    async fn cleared_legacy_history_is_not_reimported_on_restart() {
        let temp = tempfile::tempdir().unwrap();
        let queue_path = temp.path().join("queue.db");
        let entry = crate::database::LegacyQueueEntry {
            image_id: 9001,
            post_id: 7001,
            job: QueueJob {
                id: 0,
                host: HostId::DPicMe,
                source_url: "https://dpic.me/legacy.jpg".into(),
                thumbnail_url: String::new(),
                image_index_zero_based: 0,
                force_order: false,
                destination_directory: temp.path().join("downloads"),
            },
            status: QueueStatus::Finished,
            filename: Some("legacy.jpg".into()),
            bytes_written: 4,
            expected_bytes: Some(4),
            destination_path: Some(temp.path().join("downloads/legacy.jpg").to_string_lossy().into_owned()),
        };
        let make_pipeline = || HostPipeline::new(
            &NetworkConfig::default(), None, None, temp.path(), false,
        ).unwrap();
        let queue = QueueManager::persistent(make_pipeline(), QueueSettings::default(), &queue_path).unwrap();
        assert_eq!(queue.import_legacy(vec![entry.clone()]).await.unwrap(), 1);
        queue.clear_finished().await.unwrap();
        queue.shutdown().await.unwrap();

        let restored = QueueManager::persistent(make_pipeline(), QueueSettings::default(), &queue_path).unwrap();
        assert_eq!(restored.import_legacy(vec![entry]).await.unwrap(), 0);
        assert_eq!(restored.snapshot().await.unwrap().items.len(), 0);
        restored.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn new_queue_starts_empty() {
        let temp = tempfile::tempdir().unwrap();
        let pipeline = HostPipeline::new(
            &NetworkConfig::default(),
            None,
            None,
            temp.path(),
            false,
        )
        .unwrap();
        let queue = QueueManager::new(pipeline, QueueSettings::default());
        let snapshot = queue.snapshot().await.unwrap();
        assert_eq!(snapshot.running, 0);
        assert_eq!(snapshot.pending, 0);
        assert_eq!(snapshot.remaining, 0);
        queue.shutdown().await.unwrap();
    }
}
