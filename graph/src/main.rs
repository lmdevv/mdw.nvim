//! CLI entrypoint, RAII terminal guard, and interactive event loop for `mdw-graph`.

use std::io::{self, Stdout};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use clap::Parser;
use crossterm::cursor::{Hide, Show};
use crossterm::event::{
    self, DisableMouseCapture, EnableMouseCapture, Event, KeyCode, KeyEvent, KeyEventKind,
    KeyModifiers, MouseButton, MouseEvent, MouseEventKind,
};
use crossterm::execute;
use crossterm::terminal::{
    EnterAlternateScreen, LeaveAlternateScreen, disable_raw_mode, enable_raw_mode,
};
use ratatui::Terminal;
use ratatui::backend::CrosstermBackend;

use mdw_graph::app::{
    Action, AppInit, AppState, Effect, InspectorState, Mode, apply_obsidian_filter_defaults,
};
use mdw_graph::ipc::{HostBridge, HostMessage};
use mdw_graph::model::{FilterConfig, NodeKind, OpenMode, OpenTarget};
use mdw_graph::render::{render, render_snapshot_to_string};
use mdw_graph::scan::{ObsidianGraphDefaults, ScanOptions, scan_workspace};
use mdw_graph::viewport::NavDir;
use mdw_graph::watch::WorkspaceWatcher;

const TICK_RATE: Duration = Duration::from_millis(33);

#[derive(Parser, Debug)]
#[command(
    name = "mdw-graph",
    version,
    about = "Interactive Markdown workspace graph view TUI for mdw.nvim"
)]
struct Cli {
    /// Workspace root directory (defaults to current directory).
    path: Option<PathBuf>,

    /// Unix domain socket path for bidirectional Neovim IPC.
    #[arg(long)]
    ipc: Option<PathBuf>,

    /// Comma-separated Markdown note file extensions (e.g. md,markdown,mdx).
    #[arg(long)]
    extensions: Option<String>,

    /// Pre-select a note by path, title, stem, or alias.
    #[arg(long)]
    select: Option<String>,

    /// Start in local graph scope centered on this note.
    #[arg(long)]
    local: Option<String>,

    /// Local graph BFS hop depth (1..=5).
    #[arg(long, default_value_t = 1, value_parser = clap::value_parser!(u8).range(1..=5))]
    depth: u8,

    /// Show tag nodes.
    #[arg(long, conflicts_with = "no_tags")]
    tags: bool,
    /// Hide tag nodes.
    #[arg(long, conflicts_with = "tags")]
    no_tags: bool,

    /// Show folder hierarchy nodes.
    #[arg(long, conflicts_with = "no_folders")]
    folders: bool,
    /// Hide folder hierarchy nodes.
    #[arg(long, conflicts_with = "folders")]
    no_folders: bool,

    /// Show attachment nodes.
    #[arg(long, conflicts_with = "no_attachments")]
    attachments: bool,
    /// Hide attachment nodes.
    #[arg(long, conflicts_with = "attachments")]
    no_attachments: bool,

    /// Show orphan (degree-0) note nodes.
    #[arg(long, conflicts_with = "no_orphans")]
    orphans: bool,
    /// Hide orphan (degree-0) note nodes.
    #[arg(long, conflicts_with = "orphans")]
    no_orphans: bool,

    /// Show unresolved link placeholder nodes.
    #[arg(long, conflicts_with = "no_unresolved")]
    unresolved: bool,
    /// Hide unresolved link placeholder nodes.
    #[arg(long, conflicts_with = "unresolved")]
    no_unresolved: bool,

    /// Draw directional arrows on edges.
    #[arg(long, conflicts_with = "no_arrows")]
    arrows: bool,
    /// Hide directional arrows on edges.
    #[arg(long, conflicts_with = "arrows")]
    no_arrows: bool,

    /// Disable deterministic folder color coding.
    #[arg(long)]
    no_folder_colors: bool,

    /// Print workspace graph statistics and exit.
    #[arg(long)]
    dump_stats: bool,

    /// Render a single ASCII/Braille frame at WxH (e.g. 100x30) and exit.
    #[arg(long, value_name = "WxH")]
    snapshot: Option<String>,
}

fn scan_options_from_cli(cli: &Cli) -> ScanOptions {
    match &cli.extensions {
        Some(csv) => {
            let exts: Vec<String> = csv
                .split(',')
                .map(|s| s.trim().trim_start_matches('.').to_lowercase())
                .filter(|s| !s.is_empty())
                .collect();
            if exts.is_empty() {
                ScanOptions::default()
            } else {
                ScanOptions { extensions: exts }
            }
        }
        None => ScanOptions::default(),
    }
}

fn resolve_filter(cli: &Cli, obsidian: Option<&ObsidianGraphDefaults>) -> FilterConfig {
    let mut filter = FilterConfig::default();
    if let Some(obs) = obsidian {
        apply_obsidian_filter_defaults(&mut filter, obs);
    }
    if cli.tags {
        filter.show_tags = true;
    } else if cli.no_tags {
        filter.show_tags = false;
    }
    if cli.folders {
        filter.show_folders = true;
    } else if cli.no_folders {
        filter.show_folders = false;
    }
    if cli.attachments {
        filter.show_attachments = true;
    } else if cli.no_attachments {
        filter.show_attachments = false;
    }
    if cli.orphans {
        filter.show_orphans = true;
    } else if cli.no_orphans {
        filter.show_orphans = false;
    }
    if cli.unresolved {
        filter.show_unresolved = true;
    } else if cli.no_unresolved {
        filter.show_unresolved = false;
    }
    if cli.arrows {
        filter.show_arrows = true;
    } else if cli.no_arrows {
        filter.show_arrows = false;
    }
    if cli.no_folder_colors {
        filter.color_by_folder = false;
    }
    filter
}

fn parse_dimensions(spec: &str) -> Result<(u16, u16)> {
    let lower = spec.trim().to_lowercase();
    let Some((w_str, h_str)) = lower.split_once('x') else {
        bail!("invalid snapshot dimensions '{spec}': expected WxH (e.g. 100x30)");
    };
    let w: u16 = w_str
        .parse()
        .with_context(|| format!("invalid width in '{spec}'"))?;
    let h: u16 = h_str
        .parse()
        .with_context(|| format!("invalid height in '{spec}'"))?;
    if w == 0 || h == 0 {
        bail!("snapshot dimensions must be positive: '{spec}'");
    }
    Ok((w, h))
}

fn print_stats(app: &AppState) {
    let mut notes = 0usize;
    let mut folders = 0usize;
    let mut attachments = 0usize;
    let mut unresolved = 0usize;
    let mut tags = 0usize;
    for node in &app.graph.nodes {
        match node.kind {
            NodeKind::Note => notes += 1,
            NodeKind::Folder => folders += 1,
            NodeKind::Attachment => attachments += 1,
            NodeKind::Unresolved => unresolved += 1,
            NodeKind::Tag => tags += 1,
        }
    }
    let stats = serde_json::json!({
        "root": app.graph.root.to_string_lossy(),
        "total_nodes": app.graph.nodes.len(),
        "total_edges": app.graph.edges.len(),
        "visible_nodes": app.visible.len(),
        "visible_edges": app.visible.edges.len(),
        "kinds": {
            "notes": notes,
            "folders": folders,
            "attachments": attachments,
            "unresolved": unresolved,
            "tags": tags,
        }
    });
    println!(
        "{}",
        serde_json::to_string_pretty(&stats).expect("stats JSON serialization")
    );
}

struct TerminalGuard {
    terminal: Terminal<CrosstermBackend<Stdout>>,
    active: bool,
}

impl TerminalGuard {
    fn enter() -> Result<Self> {
        enable_raw_mode().context("failed to enable terminal raw mode")?;
        let mut stdout = io::stdout();
        execute!(stdout, EnterAlternateScreen, EnableMouseCapture, Hide)
            .context("failed to enter alternate screen")?;
        let backend = CrosstermBackend::new(stdout);
        let terminal = Terminal::new(backend).context("failed to initialize ratatui terminal")?;
        Ok(Self {
            terminal,
            active: true,
        })
    }

    fn suspend(&mut self) -> Result<()> {
        if !self.active {
            return Ok(());
        }
        disable_raw_mode()?;
        execute!(
            self.terminal.backend_mut(),
            DisableMouseCapture,
            LeaveAlternateScreen,
            Show
        )?;
        self.active = false;
        Ok(())
    }

    fn resume(&mut self) -> Result<()> {
        if self.active {
            return Ok(());
        }
        enable_raw_mode()?;
        execute!(
            self.terminal.backend_mut(),
            EnterAlternateScreen,
            EnableMouseCapture,
            Hide
        )?;
        self.terminal.clear()?;
        self.active = true;
        Ok(())
    }
}

impl Drop for TerminalGuard {
    fn drop(&mut self) {
        if self.active {
            let _ = disable_raw_mode();
            let _ = execute!(
                self.terminal.backend_mut(),
                DisableMouseCapture,
                LeaveAlternateScreen,
                Show
            );
            self.active = false;
        }
    }
}

fn install_panic_hook() {
    let prev = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let _ = disable_raw_mode();
        let _ = execute!(io::stdout(), DisableMouseCapture, LeaveAlternateScreen, Show);
        prev(info);
    }));
}

fn launch_editor(path: &Path, line: Option<usize>) -> Result<()> {
    let editor = std::env::var("VISUAL")
        .or_else(|_| std::env::var("EDITOR"))
        .unwrap_or_else(|_| "vi".to_string());
    let mut parts = editor.split_whitespace();
    let Some(program) = parts.next() else {
        bail!("$EDITOR is empty");
    };
    let mut cmd = Command::new(program);
    for arg in parts {
        cmd.arg(arg);
    }
    let base = Path::new(program)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(program);
    if let Some(line_no) = line
        && matches!(base, "nvim" | "vim" | "vi")
    {
        cmd.arg(format!("+{line_no}"));
    }
    cmd.arg(path);
    let status = cmd
        .status()
        .with_context(|| format!("failed to launch editor '{program}'"))?;
    if !status.success() {
        bail!("editor '{program}' exited with status {status}");
    }
    Ok(())
}

fn map_key_event(mode: &Mode, inspector: &InspectorState, key: KeyEvent) -> Option<Action> {
    if key.kind == KeyEventKind::Release {
        return None;
    }

    if key.modifiers.contains(KeyModifiers::CONTROL) && key.code == KeyCode::Char('c') {
        return Some(Action::Quit);
    }

    match mode {
        Mode::Search { .. } => match key.code {
            KeyCode::Esc => Some(Action::Escape),
            KeyCode::Enter => Some(Action::SearchConfirm),
            KeyCode::Backspace => Some(Action::SearchBackspace),
            KeyCode::Down | KeyCode::Tab => Some(Action::SearchNext),
            KeyCode::Up | KeyCode::BackTab => Some(Action::SearchPrev),
            KeyCode::Char('n') | KeyCode::Char('j')
                if key.modifiers.contains(KeyModifiers::CONTROL) =>
            {
                Some(Action::SearchNext)
            }
            KeyCode::Char('p') | KeyCode::Char('k')
                if key.modifiers.contains(KeyModifiers::CONTROL) =>
            {
                Some(Action::SearchPrev)
            }
            KeyCode::Char(c) if !key.modifiers.contains(KeyModifiers::CONTROL) => {
                Some(Action::SearchChar(c))
            }
            _ => None,
        },
        Mode::Query { .. } => match key.code {
            KeyCode::Esc => Some(Action::Escape),
            KeyCode::Enter => Some(Action::QueryConfirm),
            KeyCode::Backspace => Some(Action::QueryBackspace),
            KeyCode::Char('u') if key.modifiers.contains(KeyModifiers::CONTROL) => {
                Some(Action::QueryClear)
            }
            KeyCode::Char(c) if !key.modifiers.contains(KeyModifiers::CONTROL) => {
                Some(Action::QueryChar(c))
            }
            _ => None,
        },
        Mode::FilterDrawer { .. } => match key.code {
            KeyCode::Esc | KeyCode::Char('f') | KeyCode::Char('q') => Some(Action::Escape),
            KeyCode::Down | KeyCode::Char('j') => Some(Action::FilterDown),
            KeyCode::Up | KeyCode::Char('k') => Some(Action::FilterUp),
            KeyCode::Char(' ') | KeyCode::Enter => Some(Action::FilterToggleSelected),
            KeyCode::Char('[') => Some(Action::AdjustLocalDepth(-1)),
            KeyCode::Char(']') => Some(Action::AdjustLocalDepth(1)),
            _ => None,
        },
        Mode::Help => match key.code {
            KeyCode::Esc | KeyCode::Char('?') | KeyCode::Char('q') | KeyCode::Enter => {
                Some(Action::Escape)
            }
            _ => None,
        },
        Mode::Normal => {
            if inspector.open && inspector.focused {
                return match key.code {
                    KeyCode::Esc => Some(Action::Escape),
                    KeyCode::Char('q') => Some(Action::Quit),
                    KeyCode::Char('?') => Some(Action::ToggleHelp),
                    KeyCode::Char('i') => Some(Action::ToggleInspectorFocus),
                    KeyCode::Char('I') => Some(Action::ToggleInspector),
                    KeyCode::Tab => Some(Action::InspectorNextSection),
                    KeyCode::Down | KeyCode::Char('j') => Some(Action::InspectorDown),
                    KeyCode::Up | KeyCode::Char('k') => Some(Action::InspectorUp),
                    KeyCode::PageDown => Some(Action::ScrollPreview(8)),
                    KeyCode::PageUp => Some(Action::ScrollPreview(-8)),
                    KeyCode::Char('d') if key.modifiers.contains(KeyModifiers::CONTROL) => {
                        Some(Action::ScrollPreview(6))
                    }
                    KeyCode::Char('u') if key.modifiers.contains(KeyModifiers::CONTROL) => {
                        Some(Action::ScrollPreview(-6))
                    }
                    KeyCode::Enter => Some(Action::InspectorActivate),
                    KeyCode::Char('e') | KeyCode::Char('o') => {
                        Some(Action::OpenTarget(OpenMode::Edit))
                    }
                    KeyCode::Char('v') => Some(Action::OpenTarget(OpenMode::Vsplit)),
                    KeyCode::Char('s') => Some(Action::OpenTarget(OpenMode::Split)),
                    KeyCode::Char('t') => Some(Action::OpenTarget(OpenMode::Tab)),
                    KeyCode::Char('/') => Some(Action::OpenSearch),
                    KeyCode::Char('F') => Some(Action::OpenQuery),
                    KeyCode::Char('f') => Some(Action::ToggleFilterDrawer),
                    KeyCode::Char('g') => Some(Action::ToggleLocalGraph),
                    KeyCode::Char('[') => Some(Action::AdjustLocalDepth(-1)),
                    KeyCode::Char(']') => Some(Action::AdjustLocalDepth(1)),
                    _ => None,
                };
            }

            let shift = key.modifiers.contains(KeyModifiers::SHIFT);
            match key.code {
                KeyCode::Char('q') => Some(Action::Quit),
                KeyCode::Esc => Some(Action::Escape),
                KeyCode::Char('?') => Some(Action::ToggleHelp),
                KeyCode::Char('/') => Some(Action::OpenSearch),
                KeyCode::Char('F') => Some(Action::OpenQuery),
                KeyCode::Char('f') => Some(Action::ToggleFilterDrawer),
                KeyCode::Enter | KeyCode::Char('I') => Some(Action::ToggleInspector),
                KeyCode::Char('i') => Some(Action::ToggleInspectorFocus),
                KeyCode::Tab => Some(Action::CycleNode { reverse: false }),
                KeyCode::BackTab => Some(Action::CycleNode { reverse: true }),
                KeyCode::Left if shift => Some(Action::Pan(6.0, 0.0)),
                KeyCode::Right if shift => Some(Action::Pan(-6.0, 0.0)),
                KeyCode::Up if shift => Some(Action::Pan(0.0, 3.0)),
                KeyCode::Down if shift => Some(Action::Pan(0.0, -3.0)),
                KeyCode::Left | KeyCode::Char('H') => Some(Action::SpatialMove(NavDir::Left)),
                KeyCode::Right | KeyCode::Char('L') => Some(Action::SpatialMove(NavDir::Right)),
                KeyCode::Up | KeyCode::Char('K') => Some(Action::SpatialMove(NavDir::Up)),
                KeyCode::Down | KeyCode::Char('J') => Some(Action::SpatialMove(NavDir::Down)),
                KeyCode::Char('h') => Some(Action::Pan(6.0, 0.0)),
                KeyCode::Char('l') => Some(Action::Pan(-6.0, 0.0)),
                KeyCode::Char('k') => Some(Action::Pan(0.0, 3.0)),
                KeyCode::Char('j') => Some(Action::Pan(0.0, -3.0)),
                KeyCode::Char('+') | KeyCode::Char('=') => Some(Action::Zoom {
                    factor: 1.2,
                    anchor: None,
                }),
                KeyCode::Char('-') | KeyCode::Char('_') => Some(Action::Zoom {
                    factor: 1.0 / 1.2,
                    anchor: None,
                }),
                KeyCode::Char('0') => Some(Action::FitView),
                KeyCode::Char('e') | KeyCode::Char('o') => {
                    Some(Action::OpenTarget(OpenMode::Edit))
                }
                KeyCode::Char('v') => Some(Action::OpenTarget(OpenMode::Vsplit)),
                KeyCode::Char('s') => Some(Action::OpenTarget(OpenMode::Split)),
                KeyCode::Char('t') => Some(Action::OpenTarget(OpenMode::Tab)),
                KeyCode::Char('g') => Some(Action::ToggleLocalGraph),
                KeyCode::Char('[') => Some(Action::AdjustLocalDepth(-1)),
                KeyCode::Char(']') => Some(Action::AdjustLocalDepth(1)),
                KeyCode::Char(' ') => Some(Action::TogglePause),
                KeyCode::Char('r') => Some(Action::Reheat),
                KeyCode::Char('R') => Some(Action::RequestRescan),
                _ => None,
            }
        }
    }
}

fn map_mouse_event(mouse: MouseEvent) -> Option<Action> {
    match mouse.kind {
        MouseEventKind::Moved => Some(Action::MouseMove(mouse.column, mouse.row)),
        MouseEventKind::Down(MouseButton::Left) => Some(Action::MouseDown(mouse.column, mouse.row)),
        MouseEventKind::Drag(MouseButton::Left) => Some(Action::MouseDrag(mouse.column, mouse.row)),
        MouseEventKind::Up(MouseButton::Left) => Some(Action::MouseUp(mouse.column, mouse.row)),
        MouseEventKind::ScrollUp => Some(Action::MouseScroll {
            col: mouse.column,
            row: mouse.row,
            delta: 1,
        }),
        MouseEventKind::ScrollDown => Some(Action::MouseScroll {
            col: mouse.column,
            row: mouse.row,
            delta: -1,
        }),
        _ => None,
    }
}

fn handle_effect(
    effect: Effect,
    app: &mut AppState,
    root: &Path,
    scan_opts: &ScanOptions,
    bridge: &mut Option<HostBridge>,
    watcher: &mut Option<WorkspaceWatcher>,
    guard: &mut TerminalGuard,
) -> Result<bool> {
    match effect {
        Effect::None => Ok(false),
        Effect::Quit => Ok(true),
        Effect::Rescan => {
            match scan_workspace(root, scan_opts) {
                Ok(scan) => app.reload_vault(scan),
                Err(err) => app.set_status(format!("Rescan failed: {err}")),
            }
            if let Some(w) = watcher.as_mut() {
                w.drain();
            }
            Ok(false)
        }
        Effect::Open { target, mode } => {
            if let Some(b) = bridge.as_mut() {
                b.send(&HostMessage::from_open(&target, mode))?;
                return Ok(false);
            }
            match target {
                OpenTarget::Note { path, line } => {
                    guard.suspend()?;
                    let launch_res = launch_editor(&path, line);
                    guard.resume()?;
                    if let Err(err) = launch_res {
                        app.set_status(format!("Editor error: {err}"));
                    }
                    if let Ok(scan) = scan_workspace(root, scan_opts) {
                        app.reload_vault(scan);
                    }
                    if let Some(w) = watcher.as_mut() {
                        w.drain();
                    }
                }
                OpenTarget::Unresolved { title, .. } => {
                    app.set_status(format!(
                        "Creating unresolved note \"{title}\" requires Neovim (mdw.nvim)"
                    ));
                }
            }
            Ok(false)
        }
    }
}

fn main() -> Result<()> {
    let cli = Cli::parse();
    let root = cli
        .path
        .clone()
        .unwrap_or_else(|| PathBuf::from("."));
    let scan_opts = scan_options_from_cli(&cli);
    let scan = scan_workspace(&root, &scan_opts)?;
    let canonical_root = scan.graph.root.clone();
    let filter = resolve_filter(&cli, scan.obsidian_defaults.as_ref());

    let mut app = AppState::new(
        scan,
        AppInit {
            filter,
            select: cli.select.clone(),
            local: cli.local.clone(),
            depth: cli.depth,
            ipc_connected: cli.ipc.is_some(),
        },
    );

    if cli.dump_stats {
        print_stats(&app);
        return Ok(());
    }

    if let Some(ref dim_spec) = cli.snapshot {
        let (w, h) = parse_dimensions(dim_spec)?;
        app.prewarm_and_fit(200, w, h);
        println!("{}", render_snapshot_to_string(&mut app, w, h));
        return Ok(());
    }

    let mut bridge = match &cli.ipc {
        Some(sock) => {
            let mut b = HostBridge::connect(sock)?;
            b.send(&HostMessage::Ready {
                root: canonical_root.to_string_lossy().into_owned(),
                nodes: app.graph.nodes.len(),
                edges: app.graph.edges.len(),
            })?;
            Some(b)
        }
        None => None,
    };

    let mut watcher = WorkspaceWatcher::start(&canonical_root).ok();

    install_panic_hook();
    let mut guard = TerminalGuard::enter()?;
    let size = guard.terminal.size()?;
    app.reduce(Action::Resize(size.width, size.height));
    app.prewarm_and_fit(40, size.width, size.height);

    let mut last_tick = Instant::now();
    let mut dirty = true;

    loop {
        if let Some(b) = bridge.as_mut() {
            let cmds = b.poll_commands();
            let mut should_quit = false;
            for cmd in cmds {
                let eff = app.reduce(Action::ApplyHostCommand(cmd));
                dirty = true;
                if handle_effect(
                    eff,
                    &mut app,
                    &canonical_root,
                    &scan_opts,
                    &mut bridge,
                    &mut watcher,
                    &mut guard,
                )? {
                    should_quit = true;
                    break;
                }
            }
            if should_quit || bridge.as_ref().is_some_and(HostBridge::is_closed) {
                break;
            }
        }

        if watcher
            .as_mut()
            .is_some_and(WorkspaceWatcher::poll_changed)
            && let Ok(scan) = scan_workspace(&canonical_root, &scan_opts)
        {
            app.reload_vault(scan);
            dirty = true;
        }

        if dirty || app.is_simulation_active() {
            guard.terminal.draw(|frame| render(frame, &mut app))?;
            dirty = false;
        }

        let timeout = TICK_RATE.saturating_sub(last_tick.elapsed());
        if event::poll(timeout)? {
            match event::read()? {
                Event::Key(key) => {
                    if let Some(action) = map_key_event(&app.mode, &app.inspector, key) {
                        let eff = app.reduce(action);
                        dirty = true;
                        if handle_effect(
                            eff,
                            &mut app,
                            &canonical_root,
                            &scan_opts,
                            &mut bridge,
                            &mut watcher,
                            &mut guard,
                        )? {
                            break;
                        }
                    }
                }
                Event::Mouse(mouse) => {
                    if let Some(action) = map_mouse_event(mouse) {
                        let eff = app.reduce(action);
                        dirty = true;
                        if handle_effect(
                            eff,
                            &mut app,
                            &canonical_root,
                            &scan_opts,
                            &mut bridge,
                            &mut watcher,
                            &mut guard,
                        )? {
                            break;
                        }
                    }
                }
                Event::Resize(w, h) => {
                    app.reduce(Action::Resize(w, h));
                    dirty = true;
                }
                _ => {}
            }
        }

        if last_tick.elapsed() >= TICK_RATE {
            last_tick = Instant::now();
            app.reduce(Action::Tick);
            if app.is_simulation_active() {
                dirty = true;
            }
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_parses_all_positive_and_negative_flags_and_ipc() {
        let cli = Cli::try_parse_from([
            "mdw-graph",
            "/tmp/vault",
            "--ipc",
            "/tmp/mdw.sock",
            "--extensions",
            "md,mdx,markdown",
            "--select",
            "Notes/Home.md",
            "--depth",
            "3",
            "--tags",
            "--no-folders",
            "--attachments",
            "--no-orphans",
            "--no-unresolved",
            "--arrows",
            "--no-folder-colors",
        ])
        .unwrap();

        assert_eq!(cli.path, Some(PathBuf::from("/tmp/vault")));
        assert_eq!(cli.ipc, Some(PathBuf::from("/tmp/mdw.sock")));
        assert_eq!(cli.select.as_deref(), Some("Notes/Home.md"));
        assert_eq!(cli.depth, 3);

        let opts = scan_options_from_cli(&cli);
        assert_eq!(opts.extensions, vec!["md", "mdx", "markdown"]);

        let filter = resolve_filter(&cli, None);
        assert!(filter.show_tags);
        assert!(!filter.show_folders);
        assert!(filter.show_attachments);
        assert!(!filter.show_orphans);
        assert!(!filter.show_unresolved);
        assert!(filter.show_arrows);
        assert!(!filter.color_by_folder);
    }

    #[test]
    fn cli_rejects_conflicting_flag_pairs_and_invalid_depth() {
        assert!(Cli::try_parse_from(["mdw-graph", "--tags", "--no-tags"]).is_err());
        assert!(Cli::try_parse_from(["mdw-graph", "--arrows", "--no-arrows"]).is_err());
        assert!(Cli::try_parse_from(["mdw-graph", "--depth", "6"]).is_err());
        assert!(Cli::try_parse_from(["mdw-graph", "--depth", "0"]).is_err());
    }

    #[test]
    fn key_mapping_covers_open_modes_inspector_and_overlays() {
        let normal = Mode::Normal;
        let unfocused = InspectorState::default();
        let focused = InspectorState {
            open: true,
            focused: true,
            ..InspectorState::default()
        };

        let press = |code: KeyCode| KeyEvent::new(code, KeyModifiers::NONE);

        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('e'))),
            Some(Action::OpenTarget(OpenMode::Edit))
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('o'))),
            Some(Action::OpenTarget(OpenMode::Edit))
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('v'))),
            Some(Action::OpenTarget(OpenMode::Vsplit))
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('s'))),
            Some(Action::OpenTarget(OpenMode::Split))
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('t'))),
            Some(Action::OpenTarget(OpenMode::Tab))
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('['))),
            Some(Action::AdjustLocalDepth(-1))
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char(']'))),
            Some(Action::AdjustLocalDepth(1))
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('F'))),
            Some(Action::OpenQuery)
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('/'))),
            Some(Action::OpenSearch)
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('f'))),
            Some(Action::ToggleFilterDrawer)
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('?'))),
            Some(Action::ToggleHelp)
        );

        // Tab cycles nodes when graph is focused, and cycles Outline/Links/Preview in inspector
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Tab)),
            Some(Action::CycleNode { reverse: false })
        );
        assert_eq!(
            map_key_event(&normal, &focused, press(KeyCode::Tab)),
            Some(Action::InspectorNextSection)
        );
        assert_eq!(
            map_key_event(&normal, &focused, press(KeyCode::Enter)),
            Some(Action::InspectorActivate)
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Enter)),
            Some(Action::ToggleInspector)
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('g'))),
            Some(Action::ToggleLocalGraph)
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('h'))),
            Some(Action::Pan(6.0, 0.0))
        );
        assert_eq!(
            map_key_event(&normal, &unfocused, press(KeyCode::Char('H'))),
            Some(Action::SpatialMove(NavDir::Left))
        );
        assert_eq!(
            map_key_event(&normal, &focused, press(KeyCode::Char('v'))),
            Some(Action::OpenTarget(OpenMode::Vsplit))
        );
        assert_eq!(
            map_key_event(&normal, &focused, press(KeyCode::Char('['))),
            Some(Action::AdjustLocalDepth(-1))
        );
        assert_eq!(
            map_key_event(&normal, &focused, press(KeyCode::Char(']'))),
            Some(Action::AdjustLocalDepth(1))
        );
        let filter_mode = Mode::FilterDrawer { cursor: 0 };
        assert_eq!(
            map_key_event(&filter_mode, &unfocused, press(KeyCode::Char('['))),
            Some(Action::AdjustLocalDepth(-1))
        );
        assert_eq!(
            map_key_event(&filter_mode, &unfocused, press(KeyCode::Char(']'))),
            Some(Action::AdjustLocalDepth(1))
        );
    }

    #[test]
    fn parse_dimensions_validates_format() {
        assert_eq!(parse_dimensions("100x30").unwrap(), (100, 30));
        assert_eq!(parse_dimensions("80X24").unwrap(), (80, 24));
        assert!(parse_dimensions("0x30").is_err());
        assert!(parse_dimensions("bad").is_err());
    }
}
