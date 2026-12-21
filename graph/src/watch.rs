//! Debounced filesystem watcher for automatic workspace reload.

use std::path::{Component, Path};
use std::sync::mpsc::{self, Receiver};
use std::time::{Duration, Instant};

use anyhow::Result;
use notify::{Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher};

const DEBOUNCE: Duration = Duration::from_millis(250);

pub struct WorkspaceWatcher {
    _watcher: RecommendedWatcher,
    rx: Receiver<Instant>,
    last_event: Option<Instant>,
}

impl WorkspaceWatcher {
    pub fn start(root: &Path) -> Result<Self> {
        let root = root.canonicalize()?;
        let event_root = root.clone();
        let (tx, rx) = mpsc::channel();
        let mut watcher = notify::recommended_watcher(move |result: notify::Result<Event>| {
            let Ok(event) = result else { return };
            if !matches!(event.kind, EventKind::Access(_))
                && event
                    .paths
                    .iter()
                    .any(|path| is_relevant_path(&event_root, path))
            {
                let _ = tx.send(Instant::now());
            }
        })?;
        watcher.watch(&root, RecursiveMode::Recursive)?;
        Ok(Self {
            _watcher: watcher,
            rx,
            last_event: None,
        })
    }

    pub fn poll_changed(&mut self) -> bool {
        while let Ok(time) = self.rx.try_recv() {
            self.last_event = Some(time);
        }
        if self
            .last_event
            .is_some_and(|time| time.elapsed() >= DEBOUNCE)
        {
            self.last_event = None;
            return true;
        }
        false
    }

    pub fn drain(&mut self) {
        while self.rx.try_recv().is_ok() {}
        self.last_event = None;
    }
}

fn is_relevant_path(root: &Path, path: &Path) -> bool {
    let Ok(relative) = path.strip_prefix(root) else {
        return false;
    };
    if relative == Path::new(".obsidian/graph.json") {
        return true;
    }
    relative.components().all(|component| {
        let Component::Normal(name) = component else {
            return false;
        };
        let name = name.to_string_lossy();
        !name.starts_with('.')
            && name != "node_modules"
            && name != "target"
            && !name.ends_with(".swp")
            && !name.ends_with(".swx")
            && !name.ends_with('~')
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, thread};
    use tempfile::tempdir;

    #[test]
    fn filters_workspace_paths() {
        let root = Path::new("/tmp/.workspace");
        for path in [
            "note.md",
            "notes",
            "assets/image.png",
            ".obsidian/graph.json",
        ] {
            assert!(is_relevant_path(root, &root.join(path)), "{path}");
        }
        for path in [
            ".obsidian",
            ".obsidian/workspace.json",
            ".obsidian/plugins/graph.json",
            "notes/.obsidian/graph.json",
            ".git/index",
            "src/node_modules/pkg/index.js",
            "target/debug",
            "folder/.hidden/note.md",
            ".hidden.md",
            "note.md.swp",
            "note.md.swx",
            "note.md~",
            "../outside.md",
            "/tmp/elsewhere.md",
        ] {
            assert!(!is_relevant_path(root, &root.join(path)), "{path}");
        }
    }

    #[test]
    fn debounces_live_note_writes() {
        let dir = tempdir().unwrap();
        let mut watcher = WorkspaceWatcher::start(dir.path()).unwrap();
        let start = Instant::now();
        fs::write(dir.path().join("new.md"), "hello").unwrap();
        while !watcher.poll_changed() {
            assert!(start.elapsed() < Duration::from_secs(5), "no reload");
            thread::sleep(Duration::from_millis(10));
        }
        assert!(start.elapsed() >= DEBOUNCE);
        assert!(!watcher.poll_changed());
    }

    #[test]
    fn drain_discards_pending_and_queued_events() {
        let dir = tempdir().unwrap();
        let mut watcher = WorkspaceWatcher::start(dir.path()).unwrap();
        let note = dir.path().join("edit.md");
        fs::write(&note, "first save").unwrap();
        let start = Instant::now();
        while watcher.last_event.is_none() {
            assert!(!watcher.poll_changed());
            assert!(start.elapsed() < Duration::from_secs(5), "no save event");
            thread::sleep(Duration::from_millis(10));
        }

        fs::write(&note, "second save").unwrap();
        thread::sleep(DEBOUNCE);
        watcher.drain();
        assert!(!watcher.poll_changed());
        assert!(watcher.last_event.is_none());
    }
}
