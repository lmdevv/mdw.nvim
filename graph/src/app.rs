//! Pure Elm-style TUI state machine for `mdw-graph`.

use std::collections::HashMap;

use ratatui::layout::Rect;

use crate::filter::{build_visible_graph, search_visible_nodes};
use crate::ipc::HostCommand;
use crate::model::{
    EdgeKind, FilterConfig, GraphScope, NodeId, NodeKind, OpenMode, OpenTarget, VisibleGraph,
    VisibleIdx, WorkspaceGraph,
};
use crate::scan::{ObsidianGraphDefaults, ScanResult, read_note_preview};
use crate::sim::{Forces, Simulation};
use crate::viewport::{NavDir, Viewport};

const PREVIEW_MAX_LINES: usize = 200;
const HIT_TEST_RADIUS: f32 = 2.0;

/// Filter drawer entries in display order.
pub const FILTER_ITEMS: &[&str] = &[
    "Show tags",
    "Show folders",
    "Show attachments",
    "Show orphans",
    "Show unresolved",
    "Show arrows",
    "Color by folder",
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Mode {
    Normal,
    Search {
        query: String,
        results: Vec<VisibleIdx>,
        cursor: usize,
    },
    Query {
        input: String,
        prev_query: String,
    },
    FilterDrawer {
        cursor: usize,
    },
    Help,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InspectorFocus {
    Outline,
    Links,
    Preview,
}

impl InspectorFocus {
    pub fn next(self) -> Self {
        match self {
            Self::Outline => Self::Links,
            Self::Links => Self::Preview,
            Self::Preview => Self::Outline,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LinkDirection {
    Incoming,
    Outgoing,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct InspectorLink {
    pub target: NodeId,
    pub direction: LinkDirection,
    pub kind: EdgeKind,
    pub line: Option<usize>,
}

#[derive(Clone, Debug)]
pub struct InspectorState {
    pub open: bool,
    pub focused: bool,
    pub section: InspectorFocus,
    pub outline_cursor: usize,
    pub link_cursor: usize,
    pub preview_scroll: usize,
    pub preview_node: Option<NodeId>,
    pub preview_lines: Vec<String>,
    pub preview_error: Option<String>,
}

impl Default for InspectorState {
    fn default() -> Self {
        Self {
            open: false,
            focused: false,
            section: InspectorFocus::Outline,
            outline_cursor: 0,
            link_cursor: 0,
            preview_scroll: 0,
            preview_node: None,
            preview_lines: Vec::new(),
            preview_error: None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CameraMode {
    AutoFit,
    Free,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DragState {
    Pan { last_col: u16, last_row: u16 },
    Node { idx: VisibleIdx, moved: bool },
}

#[derive(Clone, Debug, PartialEq)]
pub enum Action {
    Tick,
    Resize(u16, u16),
    Pan(f32, f32),
    Zoom {
        factor: f32,
        anchor: Option<(f32, f32)>,
    },
    FitView,
    CycleNode {
        reverse: bool,
    },
    SpatialMove(NavDir),
    ToggleInspector,
    ToggleInspectorFocus,
    InspectorUp,
    InspectorDown,
    InspectorActivate,
    InspectorNextSection,
    ScrollPreview(i16),
    OpenTarget(OpenMode),
    ToggleLocalGraph,
    AdjustLocalDepth(i8),
    OpenSearch,
    SearchChar(char),
    SearchBackspace,
    SearchNext,
    SearchPrev,
    SearchConfirm,
    ToggleFilterDrawer,
    FilterUp,
    FilterDown,
    FilterToggleSelected,
    OpenQuery,
    QueryChar(char),
    QueryBackspace,
    QueryClear,
    QueryConfirm,
    TogglePause,
    Reheat,
    RequestRescan,
    ToggleHelp,
    Escape,
    Quit,
    MouseMove(u16, u16),
    MouseDown(u16, u16),
    MouseDrag(u16, u16),
    MouseUp(u16, u16),
    MouseScroll {
        col: u16,
        row: u16,
        delta: i8,
    },
    ApplyHostCommand(HostCommand),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Effect {
    None,
    Quit,
    Rescan,
    Open {
        target: OpenTarget,
        mode: OpenMode,
    },
}

#[derive(Clone, Debug)]
pub struct AppInit {
    pub filter: FilterConfig,
    pub select: Option<String>,
    pub local: Option<String>,
    pub depth: u8,
    pub ipc_connected: bool,
}

impl Default for AppInit {
    fn default() -> Self {
        Self {
            filter: FilterConfig::default(),
            select: None,
            local: None,
            depth: 1,
            ipc_connected: false,
        }
    }
}

/// Applies `.obsidian/graph.json` filter defaults onto a [`FilterConfig`].
pub fn apply_obsidian_filter_defaults(
    filter: &mut FilterConfig,
    defaults: &ObsidianGraphDefaults,
) {
    if let Some(v) = defaults.show_tags {
        filter.show_tags = v;
    }
    if let Some(v) = defaults.show_attachments {
        filter.show_attachments = v;
    }
    if let Some(hide) = defaults.hide_unresolved {
        filter.show_unresolved = !hide;
    }
    if let Some(v) = defaults.show_orphans {
        filter.show_orphans = v;
    }
    if let Some(v) = defaults.show_arrow {
        filter.show_arrows = v;
    }
    if let Some(ref s) = defaults.search {
        filter.query = s.clone();
    }
}

/// Converts optional `.obsidian/graph.json` physics parameters into simulation [`Forces`].
///
/// Obsidian stores `repelStrength` as a positive scale (typically ~10.0), while
/// [`Forces::repel`] is negative (~-1000.0).
pub fn forces_from_obsidian(defaults: Option<&ObsidianGraphDefaults>) -> Forces {
    let mut forces = Forces::default();
    let Some(d) = defaults else {
        return forces;
    };
    if let Some(c) = d.center_strength
        && c.is_finite()
        && c >= 0.0
    {
        forces.center = c.clamp(0.0, 2.0);
    }
    if let Some(r) = d.repel_strength
        && r.is_finite()
        && r > 0.0
    {
        forces.repel = -(r.abs() * 100.0).clamp(100.0, 5000.0);
    }
    if let Some(ls) = d.link_strength
        && ls.is_finite()
        && ls >= 0.0
    {
        forces.link_strength = ls.clamp(0.0, 5.0);
    }
    if let Some(ld) = d.link_distance
        && ld.is_finite()
        && ld > 0.0
    {
        forces.link_distance = ld.clamp(20.0, 2000.0);
    }
    forces
}

#[derive(Clone, Debug)]
pub struct AppState {
    pub graph: WorkspaceGraph,
    pub visible: VisibleGraph,
    pub sim: Simulation,
    pub viewport: Viewport,
    pub filter: FilterConfig,
    pub scope: GraphScope,
    pub local_depth: u8,
    pub selected: Option<VisibleIdx>,
    pub hovered: Option<VisibleIdx>,
    pub mode: Mode,
    pub inspector: InspectorState,
    pub camera_mode: CameraMode,
    pub drag: Option<DragState>,
    pub ipc_connected: bool,
    pub status_message: Option<String>,
    pub canvas_area: Rect,
    pub inspector_area: Rect,
    pub terminal_size: (u16, u16),
    last_positions: HashMap<NodeId, (f32, f32)>,
}

impl AppState {
    pub fn new(scan: ScanResult, init: AppInit) -> Self {
        let local_depth = init.depth.clamp(1, 5);
        let forces = forces_from_obsidian(scan.obsidian_defaults.as_ref());
        let graph = scan.graph;

        let mut status_message = None;
        let mut scope = GraphScope::Global;
        let mut target_node_id = None;

        if let Some(ref local_query) = init.local {
            if let Some(id) = graph.resolve_query(local_query) {
                scope = GraphScope::Local {
                    center: id,
                    depth: local_depth,
                };
                target_node_id = Some(id);
            } else {
                status_message = Some(format!("Local center not found: {local_query}"));
            }
        } else if let Some(ref select_query) = init.select {
            if let Some(id) = graph.resolve_query(select_query) {
                target_node_id = Some(id);
            } else {
                status_message = Some(format!("Note not found: {select_query}"));
            }
        }

        let visible = build_visible_graph(&graph, &init.filter, scope);
        let empty_pos = HashMap::new();
        let sim = Simulation::from_visible(&visible, &empty_pos, forces);
        let selected = target_node_id.and_then(|id| visible.visible_index(id));

        let mut app = Self {
            graph,
            visible,
            sim,
            viewport: Viewport::default(),
            filter: init.filter,
            scope,
            local_depth,
            selected,
            hovered: None,
            mode: Mode::Normal,
            inspector: InspectorState::default(),
            camera_mode: CameraMode::AutoFit,
            drag: None,
            ipc_connected: init.ipc_connected,
            status_message,
            canvas_area: Rect::new(0, 0, 80, 23),
            inspector_area: Rect::default(),
            terminal_size: (80, 24),
            last_positions: HashMap::new(),
        };
        app.fit_view_bounds();
        app
    }

    pub fn set_status(&mut self, msg: impl Into<String>) {
        self.status_message = Some(msg.into());
    }

    pub fn selected_node_id(&self) -> Option<NodeId> {
        self.selected
            .and_then(|idx| self.visible.nodes.get(idx.0).copied())
    }

    pub fn is_simulation_active(&self) -> bool {
        !self.sim.paused && !self.sim.bodies().is_empty() && self.sim.alpha > self.sim.alpha_min
    }

    /// Prewarms the simulation and fits the viewport for a target canvas size.
    pub fn prewarm_and_fit(&mut self, ticks: usize, width: u16, height: u16) {
        self.terminal_size = (width, height);
        self.canvas_area = Rect::new(0, 0, width, height.saturating_sub(1));
        self.sim.prewarm(ticks);
        self.fit_view_bounds();
    }

    /// Reloads the workspace graph while preserving node positions and selection by canonical key.
    pub fn reload_vault(&mut self, scan: ScanResult) {
        self.capture_positions();

        let prev_positions_by_key: HashMap<String, (f32, f32)> = self
            .last_positions
            .iter()
            .filter_map(|(&id, &pos)| {
                self.graph
                    .nodes
                    .get(id.0)
                    .map(|node| (node.key.clone(), pos))
            })
            .collect();

        let prev_selected_key = self
            .selected_node_id()
            .and_then(|id| self.graph.nodes.get(id.0))
            .map(|n| n.key.clone());

        let prev_local_center_key = match self.scope {
            GraphScope::Local { center, depth } => self
                .graph
                .nodes
                .get(center.0)
                .map(|n| (n.key.clone(), depth)),
            GraphScope::Global => None,
        };

        let was_paused = self.sim.paused;
        let forces = forces_from_obsidian(scan.obsidian_defaults.as_ref());
        self.graph = scan.graph;

        let mut mapped_positions = HashMap::with_capacity(prev_positions_by_key.len());
        for (key, pos) in prev_positions_by_key {
            if let Some(&new_id) = self.graph.by_key.get(&key) {
                mapped_positions.insert(new_id, pos);
            }
        }
        self.last_positions = mapped_positions;

        self.scope = match prev_local_center_key {
            Some((center_key, depth)) => match self.graph.by_key.get(&center_key).copied() {
                Some(new_center) => GraphScope::Local {
                    center: new_center,
                    depth,
                },
                None => GraphScope::Global,
            },
            None => GraphScope::Global,
        };

        self.visible = build_visible_graph(&self.graph, &self.filter, self.scope);
        self.sim = Simulation::from_visible(&self.visible, &self.last_positions, forces);
        self.sim.paused = was_paused;

        self.selected = prev_selected_key
            .and_then(|key| self.graph.by_key.get(&key).copied())
            .and_then(|id| self.visible.visible_index(id));
        self.hovered = None;
        self.drag = None;

        if self.camera_mode == CameraMode::AutoFit {
            self.fit_view_bounds();
        }
        if self.inspector.open {
            self.inspector.preview_node = None;
            self.refresh_preview();
        }

        self.status_message = Some(format!(
            "Reloaded ({} nodes, {} edges)",
            self.visible.len(),
            self.visible.edges.len()
        ));
    }

    /// Returns ordered backlinks (`Incoming`) followed by outgoing links (`Outgoing`) for `node_id`.
    pub fn inspector_links(&self, node_id: NodeId) -> Vec<InspectorLink> {
        let mut incoming: Vec<InspectorLink> = self
            .graph
            .in_neighbors(node_id)
            .into_iter()
            .filter(|(src, _, _)| *src != node_id)
            .map(|(source, kind, line)| InspectorLink {
                target: source,
                direction: LinkDirection::Incoming,
                kind,
                line,
            })
            .collect();
        incoming.sort_by(|a, b| {
            let na = self.graph.node(a.target);
            let nb = self.graph.node(b.target);
            na.title
                .to_lowercase()
                .cmp(&nb.title.to_lowercase())
                .then_with(|| na.key.cmp(&nb.key))
        });

        let mut outgoing: Vec<InspectorLink> = self
            .graph
            .out_neighbors(node_id)
            .into_iter()
            .filter(|(dst, _, _)| *dst != node_id)
            .map(|(target, kind, line)| InspectorLink {
                target,
                direction: LinkDirection::Outgoing,
                kind,
                line,
            })
            .collect();
        outgoing.sort_by(|a, b| {
            let na = self.graph.node(a.target);
            let nb = self.graph.node(b.target);
            na.title
                .to_lowercase()
                .cmp(&nb.title.to_lowercase())
                .then_with(|| na.key.cmp(&nb.key))
        });

        incoming.extend(outgoing);
        incoming
    }

    /// Returns the boolean value for filter drawer row `idx`.
    pub fn filter_item_enabled(&self, idx: usize) -> bool {
        match idx {
            0 => self.filter.show_tags,
            1 => self.filter.show_folders,
            2 => self.filter.show_attachments,
            3 => self.filter.show_orphans,
            4 => self.filter.show_unresolved,
            5 => self.filter.show_arrows,
            6 => self.filter.color_by_folder,
            _ => false,
        }
    }

    /// Pure state transition function returning any host/runtime [`Effect`].
    pub fn reduce(&mut self, action: Action) -> Effect {
        match action {
            Action::Tick => {
                if self.sim.step_once() && self.camera_mode == CameraMode::AutoFit {
                    self.fit_view_bounds();
                }
                Effect::None
            }
            Action::Resize(w, h) => {
                self.terminal_size = (w, h);
                if self.camera_mode == CameraMode::AutoFit {
                    self.fit_view_bounds();
                }
                Effect::None
            }
            Action::Pan(dx, dy) => {
                self.viewport.pan_cells(dx, dy);
                self.camera_mode = CameraMode::Free;
                Effect::None
            }
            Action::Zoom { factor, anchor } => {
                self.viewport
                    .zoom_by(factor, anchor, self.canvas_area.width, self.canvas_area.height);
                self.camera_mode = CameraMode::Free;
                Effect::None
            }
            Action::FitView => {
                self.camera_mode = CameraMode::AutoFit;
                self.fit_view_bounds();
                Effect::None
            }
            Action::CycleNode { reverse } => {
                self.cycle_selection(reverse);
                Effect::None
            }
            Action::SpatialMove(dir) => {
                self.spatial_move(dir);
                Effect::None
            }
            Action::ToggleInspector => {
                self.inspector.open = !self.inspector.open;
                if self.inspector.open {
                    self.refresh_preview();
                } else {
                    self.inspector.focused = false;
                }
                Effect::None
            }
            Action::ToggleInspectorFocus => {
                if !self.inspector.open {
                    self.inspector.open = true;
                    self.inspector.focused = true;
                    self.refresh_preview();
                } else {
                    self.inspector.focused = !self.inspector.focused;
                }
                Effect::None
            }
            Action::InspectorUp => {
                self.move_inspector_cursor(-1);
                Effect::None
            }
            Action::InspectorDown => {
                self.move_inspector_cursor(1);
                Effect::None
            }
            Action::InspectorNextSection => {
                self.inspector.section = self.inspector.section.next();
                if self.inspector.section == InspectorFocus::Preview {
                    self.refresh_preview();
                }
                Effect::None
            }
            Action::ScrollPreview(delta) => {
                self.scroll_preview(delta);
                Effect::None
            }
            Action::InspectorActivate => self.activate_inspector(),
            Action::OpenTarget(mode) => self.open_current_target(mode),
            Action::ToggleLocalGraph => {
                self.toggle_local_graph();
                Effect::None
            }
            Action::AdjustLocalDepth(delta) => {
                self.adjust_local_depth(delta);
                Effect::None
            }
            Action::OpenSearch => {
                let results = default_search_results(&self.graph, &self.visible);
                self.mode = Mode::Search {
                    query: String::new(),
                    results,
                    cursor: 0,
                };
                Effect::None
            }
            Action::SearchChar(ch) => {
                if let Mode::Search {
                    query,
                    results,
                    cursor,
                } = &mut self.mode
                {
                    query.push(ch);
                    let next_results = if query.trim().is_empty() {
                        default_search_results(&self.graph, &self.visible)
                    } else {
                        search_visible_nodes(&self.graph, &self.visible, query)
                    };
                    *results = next_results;
                    *cursor = 0;
                }
                Effect::None
            }
            Action::SearchBackspace => {
                if let Mode::Search {
                    query,
                    results,
                    cursor,
                } = &mut self.mode
                {
                    query.pop();
                    let next_results = if query.trim().is_empty() {
                        default_search_results(&self.graph, &self.visible)
                    } else {
                        search_visible_nodes(&self.graph, &self.visible, query)
                    };
                    *results = next_results;
                    *cursor = 0;
                }
                Effect::None
            }
            Action::SearchNext => {
                if let Mode::Search {
                    results, cursor, ..
                } = &mut self.mode
                    && !results.is_empty()
                {
                    *cursor = (*cursor + 1) % results.len();
                }
                Effect::None
            }
            Action::SearchPrev => {
                if let Mode::Search {
                    results, cursor, ..
                } = &mut self.mode
                    && !results.is_empty()
                {
                    *cursor = if *cursor == 0 {
                        results.len() - 1
                    } else {
                        *cursor - 1
                    };
                }
                Effect::None
            }
            Action::SearchConfirm => {
                let picked = if let Mode::Search {
                    results, cursor, ..
                } = &self.mode
                {
                    results.get(*cursor).copied()
                } else {
                    None
                };
                self.mode = Mode::Normal;
                if let Some(idx) = picked {
                    self.select_visible(Some(idx));
                    self.center_on_visible(idx);
                }
                Effect::None
            }
            Action::ToggleFilterDrawer => {
                self.mode = match self.mode {
                    Mode::FilterDrawer { .. } => Mode::Normal,
                    _ => Mode::FilterDrawer { cursor: 0 },
                };
                Effect::None
            }
            Action::FilterUp => {
                if let Mode::FilterDrawer { cursor } = &mut self.mode {
                    *cursor = if *cursor == 0 {
                        FILTER_ITEMS.len() - 1
                    } else {
                        *cursor - 1
                    };
                }
                Effect::None
            }
            Action::FilterDown => {
                if let Mode::FilterDrawer { cursor } = &mut self.mode {
                    *cursor = (*cursor + 1) % FILTER_ITEMS.len();
                }
                Effect::None
            }
            Action::FilterToggleSelected => {
                if let Mode::FilterDrawer { cursor } = self.mode {
                    self.toggle_filter_item(cursor);
                }
                Effect::None
            }
            Action::OpenQuery => {
                self.mode = Mode::Query {
                    input: self.filter.query.clone(),
                    prev_query: self.filter.query.clone(),
                };
                Effect::None
            }
            Action::QueryChar(ch) => {
                if let Mode::Query { input, .. } = &mut self.mode {
                    input.push(ch);
                    self.filter.query = input.clone();
                    self.rebuild_visible_graph(false);
                }
                Effect::None
            }
            Action::QueryBackspace => {
                if let Mode::Query { input, .. } = &mut self.mode {
                    input.pop();
                    self.filter.query = input.clone();
                    self.rebuild_visible_graph(false);
                }
                Effect::None
            }
            Action::QueryClear => {
                if let Mode::Query { input, .. } = &mut self.mode {
                    input.clear();
                    self.filter.query.clear();
                    self.rebuild_visible_graph(false);
                }
                Effect::None
            }
            Action::QueryConfirm => {
                if matches!(self.mode, Mode::Query { .. }) {
                    self.mode = Mode::Normal;
                }
                Effect::None
            }
            Action::TogglePause => {
                self.sim.toggle_pause();
                self.status_message = Some(if self.sim.paused {
                    "Simulation paused".to_string()
                } else {
                    "Simulation resumed".to_string()
                });
                Effect::None
            }
            Action::Reheat => {
                self.sim.paused = false;
                self.sim.reheat(0.8);
                self.status_message = Some("Layout reheated".to_string());
                Effect::None
            }
            Action::RequestRescan => Effect::Rescan,
            Action::ToggleHelp => {
                self.mode = match self.mode {
                    Mode::Help => Mode::Normal,
                    _ => Mode::Help,
                };
                Effect::None
            }
            Action::Escape => {
                match self.mode.clone() {
                    Mode::Query { prev_query, .. } => {
                        self.filter.query = prev_query;
                        self.mode = Mode::Normal;
                        self.rebuild_visible_graph(false);
                    }
                    Mode::Search { .. } | Mode::FilterDrawer { .. } | Mode::Help => {
                        self.mode = Mode::Normal;
                    }
                    Mode::Normal => {
                        if self.inspector.focused {
                            self.inspector.focused = false;
                        } else if self.inspector.open {
                            self.inspector.open = false;
                        } else if self.selected.is_some() {
                            self.select_visible(None);
                        } else {
                            self.status_message = None;
                        }
                    }
                }
                Effect::None
            }
            Action::Quit => Effect::Quit,
            Action::MouseMove(col, row) => {
                self.hovered = self.hit_test_terminal(col, row);
                Effect::None
            }
            Action::MouseDown(col, row) => {
                if self.in_canvas(col, row) {
                    self.inspector.focused = false;
                    if let Some(idx) = self.hit_test_terminal(col, row) {
                        self.select_visible(Some(idx));
                        let b = self.sim.body(idx);
                        self.sim.set_pin(idx, Some((b.x, b.y)));
                        self.drag = Some(DragState::Node { idx, moved: false });
                    } else {
                        self.drag = Some(DragState::Pan {
                            last_col: col,
                            last_row: row,
                        });
                    }
                } else if self.inspector.open && self.in_inspector(col, row) {
                    self.inspector.focused = true;
                }
                Effect::None
            }
            Action::MouseDrag(col, row) => {
                match self.drag {
                    Some(DragState::Node { idx, .. }) => {
                        if let Some((cx, cy)) = self.terminal_to_canvas(col, row) {
                            let (wx, wy) = self.viewport.cell_to_world(
                                cx,
                                cy,
                                self.canvas_area.width,
                                self.canvas_area.height,
                            );
                            self.sim.set_pin(idx, Some((wx, wy)));
                            self.camera_mode = CameraMode::Free;
                            self.drag = Some(DragState::Node { idx, moved: true });
                        }
                    }
                    Some(DragState::Pan { last_col, last_row }) => {
                        let dx = col as f32 - last_col as f32;
                        let dy = row as f32 - last_row as f32;
                        if dx != 0.0 || dy != 0.0 {
                            self.viewport.pan_cells(dx, dy);
                            self.camera_mode = CameraMode::Free;
                            self.drag = Some(DragState::Pan {
                                last_col: col,
                                last_row: row,
                            });
                        }
                    }
                    None => {}
                }
                Effect::None
            }
            Action::MouseUp(_col, _row) => {
                if let Some(DragState::Node { idx, .. }) = self.drag.take() {
                    self.sim.set_pin(idx, None);
                }
                Effect::None
            }
            Action::MouseScroll { col, row, delta } => {
                if self.inspector.open && self.in_inspector(col, row) {
                    let step = if delta > 0 { -3 } else { 3 };
                    self.scroll_preview(step);
                } else if let Some((cx, cy)) = self.terminal_to_canvas(col, row) {
                    let factor = if delta > 0 { 1.15 } else { 1.0 / 1.15 };
                    self.viewport.zoom_by(
                        factor,
                        Some((cx, cy)),
                        self.canvas_area.width,
                        self.canvas_area.height,
                    );
                    self.camera_mode = CameraMode::Free;
                }
                Effect::None
            }
            Action::ApplyHostCommand(cmd) => self.apply_host_command(cmd),
        }
    }

    fn apply_host_command(&mut self, cmd: HostCommand) -> Effect {
        match cmd {
            HostCommand::Focus { path } => {
                let Some(node_id) = self.graph.resolve_query(&path) else {
                    self.set_status(format!("Focus target not found: {path}"));
                    return Effect::None;
                };
                if self.visible.visible_index(node_id).is_none()
                    && matches!(self.scope, GraphScope::Local { .. })
                {
                    self.scope = GraphScope::Global;
                    self.rebuild_visible_graph(false);
                }
                if let Some(idx) = self.visible.visible_index(node_id) {
                    self.select_visible(Some(idx));
                    self.center_on_visible(idx);
                    let title = self.graph.node(node_id).title.clone();
                    self.set_status(format!("Focused: {title}"));
                } else {
                    let title = self.graph.node(node_id).title.clone();
                    self.set_status(format!("Node hidden by filter: {title}"));
                }
                Effect::None
            }
            HostCommand::Local { path, depth } => {
                let Some(node_id) = self.graph.resolve_query(&path) else {
                    self.set_status(format!("Local center not found: {path}"));
                    return Effect::None;
                };
                let d = depth.unwrap_or(self.local_depth).clamp(1, 5);
                self.local_depth = d;
                self.scope = GraphScope::Local {
                    center: node_id,
                    depth: d,
                };
                self.rebuild_visible_graph(true);
                let center_idx = self.visible.visible_index(node_id);
                self.select_visible(center_idx);
                let title = self.graph.node(node_id).title.clone();
                self.set_status(format!("Local graph (d={d}): {title}"));
                Effect::None
            }
            HostCommand::Global => {
                self.scope = GraphScope::Global;
                self.rebuild_visible_graph(true);
                self.set_status("Global graph");
                Effect::None
            }
            HostCommand::Rescan => Effect::Rescan,
            HostCommand::Quit => Effect::Quit,
        }
    }

    fn capture_positions(&mut self) {
        for (id, pos) in self.sim.snapshot_positions() {
            self.last_positions.insert(id, pos);
        }
    }

    fn rebuild_visible_graph(&mut self, fit: bool) {
        self.capture_positions();
        let prev_selected_id = self.selected_node_id();
        let forces = self.sim.forces;
        let was_paused = self.sim.paused;

        self.visible = build_visible_graph(&self.graph, &self.filter, self.scope);
        self.sim = Simulation::from_visible(&self.visible, &self.last_positions, forces);
        self.sim.paused = was_paused;

        self.selected = prev_selected_id.and_then(|id| self.visible.visible_index(id));
        self.hovered = None;
        self.drag = None;

        if fit {
            self.camera_mode = CameraMode::AutoFit;
            self.fit_view_bounds();
        }
        if self.inspector.open {
            self.refresh_preview();
        }
    }

    fn fit_view_bounds(&mut self) {
        if let Some((min_x, min_y, max_x, max_y)) = self.sim.bounds() {
            self.viewport.fit_bounds(
                min_x,
                min_y,
                max_x,
                max_y,
                self.canvas_area.width,
                self.canvas_area.height,
                0.82,
            );
        }
    }

    fn center_on_visible(&mut self, idx: VisibleIdx) {
        if idx.0 < self.sim.bodies().len() {
            let b = self.sim.body(idx);
            self.viewport.center_x = b.x;
            self.viewport.center_y = b.y;
            self.camera_mode = CameraMode::Free;
            self.hovered = None;
        }
    }

    fn select_visible(&mut self, idx: Option<VisibleIdx>) {
        if self.selected != idx {
            self.selected = idx;
            self.inspector.outline_cursor = 0;
            self.inspector.link_cursor = 0;
            self.inspector.preview_scroll = 0;
            if self.inspector.open {
                self.refresh_preview();
            }
        }
    }

    fn cycle_selection(&mut self, reverse: bool) {
        let len = self.visible.len();
        if len == 0 {
            self.select_visible(None);
            return;
        }
        let next = match self.selected {
            None => {
                if reverse {
                    VisibleIdx(len - 1)
                } else {
                    VisibleIdx(0)
                }
            }
            Some(VisibleIdx(i)) => {
                if reverse {
                    VisibleIdx(if i == 0 { len - 1 } else { i - 1 })
                } else {
                    VisibleIdx((i + 1) % len)
                }
            }
        };
        self.select_visible(Some(next));
        self.center_on_visible(next);
    }

    fn spatial_move(&mut self, dir: NavDir) {
        if self.visible.is_empty() {
            return;
        }
        let Some(current) = self.selected else {
            let best = self
                .visible
                .degree
                .iter()
                .enumerate()
                .max_by_key(|(_, deg)| **deg)
                .map(|(i, _)| VisibleIdx(i))
                .unwrap_or(VisibleIdx(0));
            self.select_visible(Some(best));
            self.center_on_visible(best);
            return;
        };
        if let Some(next) = self.viewport.spatial_neighbor(self.sim.bodies(), current, dir) {
            self.select_visible(Some(next));
            self.center_on_visible(next);
        }
    }

    fn move_inspector_cursor(&mut self, delta: i32) {
        let Some(node_id) = self.selected_node_id() else {
            return;
        };
        match self.inspector.section {
            InspectorFocus::Outline => {
                let len = self.graph.node(node_id).headings.len();
                if len > 0 {
                    let cur = self.inspector.outline_cursor as i32;
                    self.inspector.outline_cursor = (cur + delta).clamp(0, len as i32 - 1) as usize;
                }
            }
            InspectorFocus::Links => {
                let len = self.inspector_links(node_id).len();
                if len > 0 {
                    let cur = self.inspector.link_cursor as i32;
                    self.inspector.link_cursor = (cur + delta).clamp(0, len as i32 - 1) as usize;
                }
            }
            InspectorFocus::Preview => {
                self.scroll_preview(delta as i16);
            }
        }
    }

    fn scroll_preview(&mut self, delta: i16) {
        let max_scroll = self.inspector.preview_lines.len().saturating_sub(1);
        let next = (self.inspector.preview_scroll as i32 + delta as i32)
            .clamp(0, max_scroll as i32) as usize;
        self.inspector.preview_scroll = next;
    }

    fn activate_inspector(&mut self) -> Effect {
        let Some(node_id) = self.selected_node_id() else {
            return Effect::None;
        };
        match self.inspector.section {
            InspectorFocus::Outline => {
                let line = self
                    .graph
                    .node(node_id)
                    .headings
                    .get(self.inspector.outline_cursor)
                    .map(|h| h.line);
                self.open_node_effect(node_id, line, OpenMode::Edit)
            }
            InspectorFocus::Links => {
                let links = self.inspector_links(node_id);
                let Some(link) = links.get(self.inspector.link_cursor).copied() else {
                    return Effect::None;
                };
                if self.visible.visible_index(link.target).is_none()
                    && matches!(self.scope, GraphScope::Local { .. })
                {
                    self.scope = GraphScope::Global;
                    self.rebuild_visible_graph(false);
                }
                if let Some(vis_idx) = self.visible.visible_index(link.target) {
                    self.select_visible(Some(vis_idx));
                    self.center_on_visible(vis_idx);
                } else {
                    let title = self.graph.node(link.target).title.clone();
                    self.set_status(format!("Linked node hidden by filter: {title}"));
                }
                Effect::None
            }
            InspectorFocus::Preview => self.open_node_effect(node_id, None, OpenMode::Edit),
        }
    }

    fn open_current_target(&mut self, mode: OpenMode) -> Effect {
        let Some(node_id) = self.selected_node_id() else {
            self.set_status("No node selected");
            return Effect::None;
        };

        if self.inspector.open && self.inspector.focused {
            match self.inspector.section {
                InspectorFocus::Outline => {
                    let line = self
                        .graph
                        .node(node_id)
                        .headings
                        .get(self.inspector.outline_cursor)
                        .map(|h| h.line);
                    return self.open_node_effect(node_id, line, mode);
                }
                InspectorFocus::Links => {
                    let links = self.inspector_links(node_id);
                    if let Some(link) = links.get(self.inspector.link_cursor).copied() {
                        let line = match link.direction {
                            LinkDirection::Incoming => link.line,
                            LinkDirection::Outgoing => None,
                        };
                        return self.open_node_effect(link.target, line, mode);
                    }
                    return self.open_node_effect(node_id, None, mode);
                }
                InspectorFocus::Preview => {
                    return self.open_node_effect(node_id, None, mode);
                }
            }
        }

        self.open_node_effect(node_id, None, mode)
    }

    fn open_node_effect(&mut self, node_id: NodeId, line: Option<usize>, mode: OpenMode) -> Effect {
        let node = self.graph.node(node_id);
        match node.kind {
            NodeKind::Note | NodeKind::Attachment => {
                if let Some(path) = node.abs_path.clone() {
                    Effect::Open {
                        target: OpenTarget::Note { path, line },
                        mode,
                    }
                } else {
                    self.set_status(format!("Node has no file path: {}", node.title));
                    Effect::None
                }
            }
            NodeKind::Unresolved => {
                let source = self
                    .graph
                    .in_neighbors(node_id)
                    .into_iter()
                    .find_map(|(src_id, _, _)| {
                        self.graph
                            .node(src_id)
                            .rel_path
                            .as_ref()
                            .map(|p| p.to_string_lossy().replace('\\', "/"))
                    });
                Effect::Open {
                    target: OpenTarget::Unresolved {
                        key: node.key.clone(),
                        title: node.title.clone(),
                        source,
                    },
                    mode,
                }
            }
            NodeKind::Tag | NodeKind::Folder => {
                self.set_status(format!("Cannot open {:?} node directly", node.kind));
                Effect::None
            }
        }
    }

    fn default_local_center(&self) -> Option<NodeId> {
        if let Some(h) = self.hovered
            && let Some(&id) = self.visible.nodes.get(h.0)
        {
            return Some(id);
        }
        if let Some(id) = self.selected_node_id() {
            return Some(id);
        }
        self.visible
            .degree
            .iter()
            .copied()
            .enumerate()
            .max_by_key(|&(i, deg)| (deg, std::cmp::Reverse(i)))
            .and_then(|(i, _)| self.visible.nodes.get(i).copied())
    }

    fn toggle_local_graph(&mut self) {
        match self.scope {
            GraphScope::Local { .. } => {
                self.scope = GraphScope::Global;
                self.rebuild_visible_graph(true);
                self.set_status("Switched to global graph");
            }
            GraphScope::Global => {
                let Some(node_id) = self.default_local_center() else {
                    self.set_status("No nodes available for local graph");
                    return;
                };
                self.scope = GraphScope::Local {
                    center: node_id,
                    depth: self.local_depth,
                };
                self.rebuild_visible_graph(true);
                let center_idx = self.visible.visible_index(node_id);
                self.select_visible(center_idx);
                let title = self.graph.node(node_id).title.clone();
                let count = self.visible.len();
                let noun = if count == 1 { "node" } else { "nodes" };
                self.set_status(format!(
                    "Local graph: {title} (depth {}, {count} {noun})",
                    self.local_depth
                ));
            }
        }
    }

    fn adjust_local_depth(&mut self, delta: i8) {
        match self.scope {
            GraphScope::Local { center, depth } => {
                let next = (depth as i16 + delta as i16).clamp(1, 5) as u8;
                self.local_depth = next;
                if next != depth {
                    let prev_count = self.visible.len();
                    self.scope = GraphScope::Local {
                        center,
                        depth: next,
                    };
                    self.rebuild_visible_graph(true);
                    let center_idx = self.visible.visible_index(center);
                    self.select_visible(center_idx);
                    let count = self.visible.len();
                    let noun = if count == 1 { "node" } else { "nodes" };
                    let diff = count as isize - prev_count as isize;
                    let status = if diff > 0 {
                        format!("Local depth {next} ({count} {noun}, +{diff})")
                    } else if diff < 0 {
                        format!("Local depth {next} ({count} {noun}, {diff})")
                    } else {
                        format!("Local depth {next} ({count} {noun})")
                    };
                    self.set_status(status);
                } else {
                    let count = self.visible.len();
                    let noun = if count == 1 { "node" } else { "nodes" };
                    let bound = if delta < 0 { "min" } else { "max" };
                    self.set_status(format!("Local depth {next} ({bound}, {count} {noun})"));
                }
            }
            GraphScope::Global => {
                let Some(center) = self.default_local_center() else {
                    self.set_status("No nodes available for local graph");
                    return;
                };
                let next = (self.local_depth as i16 + delta as i16).clamp(1, 5) as u8;
                self.local_depth = next;
                self.scope = GraphScope::Local {
                    center,
                    depth: next,
                };
                self.rebuild_visible_graph(true);
                let center_idx = self.visible.visible_index(center);
                self.select_visible(center_idx);
                let title = self.graph.node(center).title.clone();
                let count = self.visible.len();
                let noun = if count == 1 { "node" } else { "nodes" };
                self.set_status(format!(
                    "Local graph: {title} (depth {next}, {count} {noun})"
                ));
            }
        }
    }

    fn toggle_filter_item(&mut self, idx: usize) {
        match idx {
            0 => self.filter.show_tags = !self.filter.show_tags,
            1 => self.filter.show_folders = !self.filter.show_folders,
            2 => self.filter.show_attachments = !self.filter.show_attachments,
            3 => self.filter.show_orphans = !self.filter.show_orphans,
            4 => self.filter.show_unresolved = !self.filter.show_unresolved,
            5 => self.filter.show_arrows = !self.filter.show_arrows,
            6 => self.filter.color_by_folder = !self.filter.color_by_folder,
            _ => return,
        }
        if idx <= 4 {
            self.rebuild_visible_graph(false);
        }
    }

    fn refresh_preview(&mut self) {
        let Some(node_id) = self.selected_node_id() else {
            self.inspector.preview_node = None;
            self.inspector.preview_lines.clear();
            self.inspector.preview_error = None;
            return;
        };
        if self.inspector.preview_node == Some(node_id) {
            return;
        }
        self.inspector.preview_node = Some(node_id);
        self.inspector.preview_scroll = 0;

        let node = self.graph.node(node_id);
        if node.kind == NodeKind::Note
            && let Some(ref abs_path) = node.abs_path
        {
            match read_note_preview(abs_path, PREVIEW_MAX_LINES) {
                Ok(text) => {
                    self.inspector.preview_lines = text.lines().map(str::to_string).collect();
                    self.inspector.preview_error = None;
                }
                Err(err) => {
                    self.inspector.preview_lines.clear();
                    self.inspector.preview_error = Some(err.to_string());
                }
            }
        } else {
            self.inspector.preview_lines.clear();
            self.inspector.preview_error = None;
        }
    }

    fn in_canvas(&self, col: u16, row: u16) -> bool {
        col >= self.canvas_area.x
            && col < self.canvas_area.x + self.canvas_area.width
            && row >= self.canvas_area.y
            && row < self.canvas_area.y + self.canvas_area.height
    }

    fn in_inspector(&self, col: u16, row: u16) -> bool {
        self.inspector_area.width > 0
            && col >= self.inspector_area.x
            && col < self.inspector_area.x + self.inspector_area.width
            && row >= self.inspector_area.y
            && row < self.inspector_area.y + self.inspector_area.height
    }

    fn terminal_to_canvas(&self, col: u16, row: u16) -> Option<(f32, f32)> {
        if !self.in_canvas(col, row) {
            return None;
        }
        Some((
            (col - self.canvas_area.x) as f32,
            (row - self.canvas_area.y) as f32,
        ))
    }

    fn hit_test_terminal(&self, col: u16, row: u16) -> Option<VisibleIdx> {
        let (cx, cy) = self.terminal_to_canvas(col, row)?;
        self.viewport.hit_test_node(
            self.sim.bodies(),
            cx,
            cy,
            self.canvas_area.width,
            self.canvas_area.height,
            HIT_TEST_RADIUS,
        )
    }
}

fn default_search_results(graph: &WorkspaceGraph, visible: &VisibleGraph) -> Vec<VisibleIdx> {
    let mut items: Vec<(usize, String, VisibleIdx)> = visible
        .nodes
        .iter()
        .enumerate()
        .map(|(i, &id)| {
            let deg = visible.degree.get(i).copied().unwrap_or(0);
            let title = graph.node(id).title.to_lowercase();
            (deg, title, VisibleIdx(i))
        })
        .collect();
    items.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
    items.into_iter().map(|(_, _, idx)| idx).collect()
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::path::PathBuf;

    use tempfile::tempdir;

    use super::*;
    use crate::scan::{ScanOptions, scan_workspace};

    fn sample_vault() -> (tempfile::TempDir, ScanResult) {
        let dir = tempdir().unwrap();
        let root = dir.path();
        fs::write(
            root.join("Alpha.md"),
            "---\ntitle: Alpha Note\ntags: [rust, notes]\naliases: [A1]\n---\n# Intro\n\nLinks to [[Beta]] and [[Ghost Note]].\n\n## Details\n\nMore text.\n",
        )
        .unwrap();
        fs::write(
            root.join("Beta.md"),
            "# Beta\n\nBack to [[Alpha]] and [[Gamma]].\n",
        )
        .unwrap();
        fs::write(root.join("Gamma.md"), "# Gamma\n\nLeaf note.\n").unwrap();
        let scan = scan_workspace(root, &ScanOptions::default()).unwrap();
        (dir, scan)
    }

    #[test]
    fn obsidian_physics_defaults_map_positive_repel_to_negative() {
        let obs = ObsidianGraphDefaults {
            center_strength: Some(0.42),
            repel_strength: Some(12.5),
            link_strength: Some(0.8),
            link_distance: Some(320.0),
            ..ObsidianGraphDefaults::default()
        };
        let forces = forces_from_obsidian(Some(&obs));
        assert!((forces.center - 0.42).abs() < 1e-5);
        assert!((forces.repel - (-1250.0)).abs() < 1e-5);
        assert!((forces.link_strength - 0.8).abs() < 1e-5);
        assert!((forces.link_distance - 320.0).abs() < 1e-5);
    }

    #[test]
    fn init_select_and_outline_open_line_effect() {
        let (_dir, scan) = sample_vault();
        let mut app = AppState::new(
            scan,
            AppInit {
                select: Some("Alpha.md".to_string()),
                ..AppInit::default()
            },
        );

        let sel_id = app.selected_node_id().expect("Alpha should be selected");
        assert_eq!(app.graph.node(sel_id).title, "Alpha Note");
        assert_eq!(app.graph.node(sel_id).headings.len(), 2);

        // Open and focus inspector on Outline, move to second heading ("Details")
        app.reduce(Action::ToggleInspectorFocus);
        assert!(app.inspector.open && app.inspector.focused);
        assert_eq!(app.inspector.section, InspectorFocus::Outline);
        app.reduce(Action::InspectorDown);
        assert_eq!(app.inspector.outline_cursor, 1);

        let second_line = app.graph.node(sel_id).headings[1].line;
        let eff = app.reduce(Action::InspectorActivate);
        match eff {
            Effect::Open {
                target: OpenTarget::Note { path, line },
                mode,
            } => {
                assert!(path.ends_with("Alpha.md"));
                assert_eq!(line, Some(second_line));
                assert_eq!(mode, OpenMode::Edit);
            }
            other => panic!("expected Open Note at heading line, got {other:?}"),
        }

        // OpenTarget(Vsplit) while outline is focused also passes heading line
        let eff_v = app.reduce(Action::OpenTarget(OpenMode::Vsplit));
        match eff_v {
            Effect::Open {
                target: OpenTarget::Note { line, .. },
                mode,
            } => {
                assert_eq!(line, Some(second_line));
                assert_eq!(mode, OpenMode::Vsplit);
            }
            other => panic!("expected Vsplit Open Note, got {other:?}"),
        }
    }

    #[test]
    fn open_unresolved_node_includes_source_note() {
        let (_dir, scan) = sample_vault();
        let mut app = AppState::new(
            scan,
            AppInit {
                select: Some("Ghost Note".to_string()),
                ..AppInit::default()
            },
        );
        let eff = app.reduce(Action::OpenTarget(OpenMode::Tab));
        match eff {
            Effect::Open {
                target: OpenTarget::Unresolved { key, title, source },
                mode,
            } => {
                assert!(key.starts_with("unresolved:"));
                assert_eq!(title, "Ghost Note");
                assert_eq!(source.as_deref(), Some("Alpha.md"));
                assert_eq!(mode, OpenMode::Tab);
            }
            other => panic!("expected Open Unresolved, got {other:?}"),
        }
    }

    #[test]
    fn local_graph_and_depth_adjustment() {
        let (_dir, scan) = sample_vault();
        let mut app = AppState::new(
            scan,
            AppInit {
                select: Some("Alpha.md".to_string()),
                ..AppInit::default()
            },
        );
        assert_eq!(app.scope, GraphScope::Global);
        let global_count = app.visible.len();

        app.reduce(Action::ToggleLocalGraph);
        assert!(matches!(app.scope, GraphScope::Local { depth: 1, .. }));
        let d1_count = app.visible.len();
        assert!(d1_count < global_count); // Gamma is 2 hops away

        app.reduce(Action::AdjustLocalDepth(1));
        assert!(matches!(app.scope, GraphScope::Local { depth: 2, .. }));
        assert_eq!(app.visible.len(), global_count);

        app.reduce(Action::AdjustLocalDepth(-1));
        assert!(matches!(app.scope, GraphScope::Local { depth: 1, .. }));
        assert_eq!(app.visible.len(), d1_count);

        // At depth 1, '[' stays at 1 and reports the lower bound status.
        app.reduce(Action::AdjustLocalDepth(-1));
        assert!(matches!(app.scope, GraphScope::Local { depth: 1, .. }));
        assert!(app.status_message.as_deref().unwrap_or("").contains("min"));

        app.reduce(Action::ToggleLocalGraph);
        assert_eq!(app.scope, GraphScope::Global);

        // Pressing '[' directly from Global enters Local graph around the selected node.
        app.reduce(Action::AdjustLocalDepth(-1));
        assert!(matches!(app.scope, GraphScope::Local { depth: 1, .. }));
        assert_eq!(app.visible.len(), d1_count);

        // Pressing ']' from Global enters Local graph at depth 2.
        app.reduce(Action::ToggleLocalGraph);
        assert_eq!(app.scope, GraphScope::Global);
        app.reduce(Action::AdjustLocalDepth(1));
        assert!(matches!(app.scope, GraphScope::Local { depth: 2, .. }));
        assert_eq!(app.visible.len(), global_count);
    }

    #[test]
    fn cycle_and_spatial_navigation_center_viewport_and_clear_hover() {
        let (_dir, scan) = sample_vault();
        let mut app = AppState::new(scan, AppInit::default());
        assert!(app.visible.len() >= 2);
        app.hovered = Some(VisibleIdx(0));

        app.reduce(Action::CycleNode { reverse: false });
        let first = app.selected.expect("cycle selects a node");
        let b1 = app.sim.body(first);
        assert_eq!(app.camera_mode, CameraMode::Free);
        assert_eq!(app.hovered, None);
        assert!((app.viewport.center_x - b1.x).abs() < 1e-4);
        assert!((app.viewport.center_y - b1.y).abs() < 1e-4);

        app.hovered = Some(first);
        app.reduce(Action::CycleNode { reverse: false });
        let second = app.selected.expect("second cycle selects next node");
        assert_ne!(second, first);
        let b2 = app.sim.body(second);
        assert_eq!(app.hovered, None);
        assert!((app.viewport.center_x - b2.x).abs() < 1e-4);
        assert!((app.viewport.center_y - b2.y).abs() < 1e-4);
    }

    #[test]
    fn host_commands_focus_local_global_rescan_quit() {
        let (_dir, scan) = sample_vault();
        let mut app = AppState::new(scan, AppInit::default());

        app.reduce(Action::ApplyHostCommand(HostCommand::Local {
            path: "Gamma.md".to_string(),
            depth: Some(1),
        }));
        assert!(matches!(app.scope, GraphScope::Local { depth: 1, .. }));
        let sel = app.selected_node_id().unwrap();
        assert_eq!(app.graph.node(sel).title, "Gamma");

        // Focusing Alpha (2 hops away from Gamma) exits local scope so Alpha becomes visible
        app.reduce(Action::ApplyHostCommand(HostCommand::Focus {
            path: "Alpha.md".to_string(),
        }));
        assert_eq!(app.scope, GraphScope::Global);
        assert_eq!(app.graph.node(app.selected_node_id().unwrap()).title, "Alpha Note");

        app.reduce(Action::ApplyHostCommand(HostCommand::Global));
        assert_eq!(app.scope, GraphScope::Global);

        assert_eq!(
            app.reduce(Action::ApplyHostCommand(HostCommand::Rescan)),
            Effect::Rescan
        );
        assert_eq!(
            app.reduce(Action::ApplyHostCommand(HostCommand::Quit)),
            Effect::Quit
        );
    }

    #[test]
    fn search_query_and_filter_drawer_transitions() {
        let (_dir, scan) = sample_vault();
        let mut app = AppState::new(scan, AppInit::default());

        // Search
        app.reduce(Action::OpenSearch);
        for ch in "bet".chars() {
            app.reduce(Action::SearchChar(ch));
        }
        app.reduce(Action::SearchConfirm);
        assert_eq!(app.mode, Mode::Normal);
        assert_eq!(
            app.graph.node(app.selected_node_id().unwrap()).title,
            "Beta"
        );

        // Live query + Escape revert
        app.reduce(Action::OpenQuery);
        for ch in "tag:rust".chars() {
            app.reduce(Action::QueryChar(ch));
        }
        assert_eq!(app.filter.query, "tag:rust");
        assert_eq!(app.visible.len(), 1);
        app.reduce(Action::Escape);
        assert_eq!(app.filter.query, "");
        assert!(app.visible.len() >= 3);

        // Filter drawer toggle show_tags (index 0)
        assert!(!app.filter.show_tags);
        app.reduce(Action::ToggleFilterDrawer);
        app.reduce(Action::FilterToggleSelected);
        assert!(app.filter.show_tags);
    }

    #[test]
    fn reload_vault_preserves_selection_and_positions() {
        let (dir, scan) = sample_vault();
        let mut app = AppState::new(
            scan,
            AppInit {
                select: Some("Beta.md".to_string()),
                ..AppInit::default()
            },
        );
        app.sim.prewarm(30);
        let beta_idx = app.selected.unwrap();
        let before = app.sim.body(beta_idx);

        // Add a new file and reload
        fs::write(dir.path().join("Delta.md"), "# Delta\n").unwrap();
        let rescan = scan_workspace(dir.path(), &ScanOptions::default()).unwrap();
        app.reload_vault(rescan);

        let after_idx = app.selected.expect("Beta selection should survive reload");
        let after_id = app.visible.nodes[after_idx.0];
        assert_eq!(app.graph.node(after_id).title, "Beta");
        let after = app.sim.body(after_idx);
        assert!((after.x - before.x).abs() < 1e-4);
        assert!((after.y - before.y).abs() < 1e-4);
        assert!(PathBuf::from(dir.path()).exists());
    }
}
