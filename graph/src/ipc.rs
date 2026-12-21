//! NDJSON Unix domain socket bridge between `mdw-graph` and a host Neovim instance.

#[cfg(not(unix))]
use std::path::Path;

#[cfg(not(unix))]
use anyhow::Result;
use serde::{Deserialize, Serialize};

use crate::model::{OpenMode, OpenTarget};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HostMessage {
    Ready {
        root: String,
        nodes: usize,
        edges: usize,
    },
    OpenNote {
        path: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        line: Option<usize>,
        mode: OpenMode,
    },
    OpenUnresolved {
        key: String,
        title: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        source: Option<String>,
        mode: OpenMode,
    },
}

impl HostMessage {
    pub fn from_open(target: &OpenTarget, mode: OpenMode) -> Self {
        match target {
            OpenTarget::Note { path, line } => Self::OpenNote {
                path: path.to_string_lossy().into_owned(),
                line: *line,
                mode,
            },
            OpenTarget::Unresolved { key, title, source } => Self::OpenUnresolved {
                key: key.clone(),
                title: title.clone(),
                source: source.clone(),
                mode,
            },
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HostCommand {
    Focus {
        path: String,
    },
    Local {
        path: String,
        #[serde(default)]
        depth: Option<u8>,
    },
    Global,
    Rescan,
    Quit,
}

#[cfg(unix)]
mod unix_impl {
    use std::io::{ErrorKind, Read, Write};
    use std::os::unix::net::UnixStream;
    use std::path::Path;
    use std::thread;
    use std::time::Duration;

    use anyhow::{Context, Result};

    use super::{HostCommand, HostMessage};

    pub struct HostBridge {
        stream: UnixStream,
        read_buf: Vec<u8>,
        closed: bool,
    }

    impl HostBridge {
        pub fn connect(path: &Path) -> Result<Self> {
            let stream = UnixStream::connect(path)
                .with_context(|| format!("failed to connect to mdw IPC socket {}", path.display()))?;
            stream
                .set_nonblocking(true)
                .context("failed to set IPC socket nonblocking")?;
            Ok(Self {
                stream,
                read_buf: Vec::with_capacity(1024),
                closed: false,
            })
        }

        pub fn send(&mut self, msg: &HostMessage) -> Result<()> {
            if self.closed {
                return Ok(());
            }
            let mut line = serde_json::to_vec(msg).context("failed to serialize IPC message")?;
            line.push(b'\n');

            let mut written = 0usize;
            let mut retries = 0u8;
            while written < line.len() {
                match self.stream.write(&line[written..]) {
                    Ok(0) => {
                        self.closed = true;
                        return Ok(());
                    }
                    Ok(n) => {
                        written += n;
                        retries = 0;
                    }
                    Err(err) if err.kind() == ErrorKind::WouldBlock && retries < 20 => {
                        retries += 1;
                        thread::sleep(Duration::from_millis(5));
                    }
                    Err(err)
                        if matches!(
                            err.kind(),
                            ErrorKind::BrokenPipe | ErrorKind::ConnectionReset
                        ) =>
                    {
                        self.closed = true;
                        return Ok(());
                    }
                    Err(err) => return Err(err).context("failed writing IPC message"),
                }
            }
            Ok(())
        }

        pub fn poll_commands(&mut self) -> Vec<HostCommand> {
            if self.closed {
                return Vec::new();
            }

            let mut chunk = [0u8; 4096];
            loop {
                match self.stream.read(&mut chunk) {
                    Ok(0) => {
                        self.closed = true;
                        break;
                    }
                    Ok(n) => self.read_buf.extend_from_slice(&chunk[..n]),
                    Err(err) if err.kind() == ErrorKind::WouldBlock => break,
                    Err(err)
                        if matches!(
                            err.kind(),
                            ErrorKind::ConnectionReset | ErrorKind::BrokenPipe
                        ) =>
                    {
                        self.closed = true;
                        break;
                    }
                    Err(_) => break,
                }
            }

            let mut commands = Vec::new();
            while let Some(pos) = self.read_buf.iter().position(|&b| b == b'\n') {
                let line: Vec<u8> = self.read_buf.drain(..=pos).collect();
                let trimmed = String::from_utf8_lossy(&line);
                let trimmed = trimmed.trim();
                if trimmed.is_empty() {
                    continue;
                }
                if let Ok(cmd) = serde_json::from_str::<HostCommand>(trimmed) {
                    commands.push(cmd);
                }
            }
            commands
        }

        pub fn is_closed(&self) -> bool {
            self.closed
        }
    }
}

#[cfg(unix)]
pub use unix_impl::HostBridge;

#[cfg(not(unix))]
pub struct HostBridge;

#[cfg(not(unix))]
impl HostBridge {
    pub fn connect(_path: &Path) -> Result<Self> {
        anyhow::bail!("Unix socket IPC is not supported on this platform")
    }

    pub fn send(&mut self, _msg: &HostMessage) -> Result<()> {
        Ok(())
    }

    pub fn poll_commands(&mut self) -> Vec<HostCommand> {
        Vec::new()
    }

    pub fn is_closed(&self) -> bool {
        true
    }
}

#[cfg(all(test, unix))]
mod tests {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixListener;
    use std::path::PathBuf;
    use std::time::{Duration, Instant};

    use tempfile::tempdir;

    use super::*;

    #[test]
    fn roundtrip_messages_and_commands_over_unix_socket() {
        let dir = tempdir().unwrap();
        let sock = dir.path().join("mdw.sock");
        let listener = UnixListener::bind(&sock).unwrap();

        let mut bridge = HostBridge::connect(&sock).unwrap();
        let (mut server, _) = listener.accept().unwrap();

        bridge
            .send(&HostMessage::Ready {
                root: "/vault".to_string(),
                nodes: 12,
                edges: 18,
            })
            .unwrap();
        bridge
            .send(&HostMessage::from_open(
                &OpenTarget::Note {
                    path: PathBuf::from("/vault/Welcome.md"),
                    line: Some(14),
                },
                OpenMode::Vsplit,
            ))
            .unwrap();
        bridge
            .send(&HostMessage::from_open(
                &OpenTarget::Unresolved {
                    key: "unresolved:brand new".to_string(),
                    title: "Brand New".to_string(),
                    source: Some("Links.md".to_string()),
                },
                OpenMode::Edit,
            ))
            .unwrap();

        let mut reader = BufReader::new(server.try_clone().unwrap());
        let mut lines = Vec::new();
        for _ in 0..3 {
            let mut buf = String::new();
            reader.read_line(&mut buf).unwrap();
            lines.push(serde_json::from_str::<HostMessage>(buf.trim()).unwrap());
        }
        assert_eq!(
            lines[0],
            HostMessage::Ready {
                root: "/vault".to_string(),
                nodes: 12,
                edges: 18,
            }
        );
        assert_eq!(
            lines[1],
            HostMessage::OpenNote {
                path: "/vault/Welcome.md".to_string(),
                line: Some(14),
                mode: OpenMode::Vsplit,
            }
        );
        assert_eq!(
            lines[2],
            HostMessage::OpenUnresolved {
                key: "unresolved:brand new".to_string(),
                title: "Brand New".to_string(),
                source: Some("Links.md".to_string()),
                mode: OpenMode::Edit,
            }
        );

        writeln!(
            server,
            "{}",
            serde_json::to_string(&HostCommand::Focus {
                path: "/vault/Search.md".to_string()
            })
            .unwrap()
        )
        .unwrap();
        writeln!(server, "not valid json").unwrap();
        writeln!(
            server,
            "{}",
            serde_json::to_string(&HostCommand::Local {
                path: "/vault/Outline.md".to_string(),
                depth: Some(2),
            })
            .unwrap()
        )
        .unwrap();
        server.flush().unwrap();

        let deadline = Instant::now() + Duration::from_secs(2);
        let mut received = Vec::new();
        while received.len() < 2 && Instant::now() < deadline {
            received.extend(bridge.poll_commands());
            std::thread::sleep(Duration::from_millis(5));
        }

        assert_eq!(
            received,
            vec![
                HostCommand::Focus {
                    path: "/vault/Search.md".to_string()
                },
                HostCommand::Local {
                    path: "/vault/Outline.md".to_string(),
                    depth: Some(2),
                },
            ]
        );
    }
}
