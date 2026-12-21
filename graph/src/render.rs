//! Braille 2x4 subpixel graph renderer, Markdown-aware inspector, and overlays.

use std::collections::HashSet;

use ratatui::Frame;
use ratatui::backend::TestBackend;
use ratatui::buffer::Buffer;
use ratatui::layout::{Constraint, Direction, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Clear, Paragraph, Widget, Wrap};

use crate::app::{
    AppState, FILTER_ITEMS, InspectorFocus, LinkDirection, Mode,
};
use crate::filter::node_matches_query;
use crate::model::{GraphScope, Node, NodeId, NodeKind, VisibleIdx};

const FOLDER_PALETTE: &[Color] = &[
    Color::Cyan,
    Color::LightBlue,
    Color::LightGreen,
    Color::LightMagenta,
    Color::LightYellow,
    Color::LightRed,
    Color::Magenta,
    Color::Blue,
];

/// Unicode Braille dot bitmasks indexed by `[col][row]` for 2x4 subpixels per cell.
const BRAILLE_BITS: [[u8; 4]; 2] = [[0x01, 0x02, 0x04, 0x40], [0x08, 0x10, 0x20, 0x80]];

/// 2x4 subpixel Braille canvas with priority-based coloring and Liang-Barsky clipped lines.
#[derive(Clone, Debug)]
pub struct BrailleCanvas {
    width: usize,
    height: usize,
    dots: Vec<u8>,
    colors: Vec<Option<Color>>,
    priorities: Vec<u8>,
}

impl BrailleCanvas {
    pub fn new(width: u16, height: u16) -> Self {
        let w = width as usize;
        let h = height as usize;
        let len = w.saturating_mul(h);
        Self {
            width: w,
            height: h,
            dots: vec![0; len],
            colors: vec![None; len],
            priorities: vec![0; len],
        }
    }

    pub fn subpixel_width(&self) -> f32 {
        (self.width * 2) as f32
    }

    pub fn subpixel_height(&self) -> f32 {
        (self.height * 4) as f32
    }

    pub fn set_dot(&mut self, px: i32, py: i32, color: Color, priority: u8) {
        if px < 0 || py < 0 {
            return;
        }
        let cx = (px as usize) / 2;
        let cy = (py as usize) / 4;
        if cx >= self.width || cy >= self.height {
            return;
        }
        let bx = (px as usize) % 2;
        let by = (py as usize) % 4;
        let idx = cy * self.width + cx;
        self.dots[idx] |= BRAILLE_BITS[bx][by];
        if self.colors[idx].is_none() || priority >= self.priorities[idx] {
            self.colors[idx] = Some(color);
            self.priorities[idx] = priority;
        }
    }

    pub fn cell_char(&self, cx: usize, cy: usize) -> Option<(char, Color)> {
        if cx >= self.width || cy >= self.height {
            return None;
        }
        let idx = cy * self.width + cx;
        let mask = self.dots[idx];
        if mask == 0 {
            return None;
        }
        let ch = char::from_u32(0x2800 + mask as u32)?;
        Some((ch, self.colors[idx].unwrap_or(Color::DarkGray)))
    }

    /// Draws a clipped line segment in subpixel coordinates using Liang-Barsky + Bresenham.
    pub fn draw_line(&mut self, x0: f32, y0: f32, x1: f32, y1: f32, color: Color, priority: u8) {
        if self.width == 0 || self.height == 0 {
            return;
        }
        let max_x = self.subpixel_width() - 1.0;
        let max_y = self.subpixel_height() - 1.0;
        let Some((cx0, cy0, cx1, cy1)) = clip_liang_barsky(x0, y0, x1, y1, 0.0, 0.0, max_x, max_y)
        else {
            return;
        };

        let mut ix0 = cx0.round() as i32;
        let mut iy0 = cy0.round() as i32;
        let ix1 = cx1.round() as i32;
        let iy1 = cy1.round() as i32;

        let dx = (ix1 - ix0).abs();
        let dy = -(iy1 - iy0).abs();
        let sx = if ix0 < ix1 { 1 } else { -1 };
        let sy = if iy0 < iy1 { 1 } else { -1 };
        let mut err = dx + dy;

        loop {
            self.set_dot(ix0, iy0, color, priority);
            if ix0 == ix1 && iy0 == iy1 {
                break;
            }
            let e2 = 2 * err;
            if e2 >= dy {
                err += dy;
                ix0 += sx;
            }
            if e2 <= dx {
                err += dx;
                iy0 += sy;
            }
        }
    }

    /// Draws an arrowhead near `(x1, y1)` pointing from `(x0, y0)` to `(x1, y1)`.
    pub fn draw_arrow(&mut self, x0: f32, y0: f32, x1: f32, y1: f32, color: Color, priority: u8) {
        let dx = x1 - x0;
        let dy = y1 - y0;
        let len = (dx * dx + dy * dy).sqrt();
        if len < 8.0 {
            return;
        }
        let ux = dx / len;
        let uy = dy / len;

        // Pull tip back slightly from target node glyph center
        let tip_x = x1 - ux * 3.5;
        let tip_y = y1 - uy * 3.5;
        let wing_len = 4.0;
        let cos_a = 0.866_025_4_f32; // cos(30 deg)
        let sin_a = 0.5_f32; // sin(30 deg)

        let left_x = tip_x - wing_len * (ux * cos_a - uy * sin_a);
        let left_y = tip_y - wing_len * (ux * sin_a + uy * cos_a);
        let right_x = tip_x - wing_len * (ux * cos_a + uy * sin_a);
        let right_y = tip_y - wing_len * (-ux * sin_a + uy * cos_a);

        self.draw_line(tip_x, tip_y, left_x, left_y, color, priority);
        self.draw_line(tip_x, tip_y, right_x, right_y, color, priority);
    }

    pub fn render_to_buffer(&self, area: Rect, buf: &mut Buffer) {
        for cy in 0..self.height.min(area.height as usize) {
            for cx in 0..self.width.min(area.width as usize) {
                if let Some((ch, color)) = self.cell_char(cx, cy) {
                    let cell = &mut buf[(area.x + cx as u16, area.y + cy as u16)];
                    cell.set_char(ch).set_fg(color);
                }
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn clip_liang_barsky(
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    xmin: f32,
    ymin: f32,
    xmax: f32,
    ymax: f32,
) -> Option<(f32, f32, f32, f32)> {
    let dx = x1 - x0;
    let dy = y1 - y0;
    let p = [-dx, dx, -dy, dy];
    let q = [x0 - xmin, xmax - x0, y0 - ymin, ymax - y0];

    let mut t0 = 0.0_f32;
    let mut t1 = 1.0_f32;

    for i in 0..4 {
        if p[i].abs() < 1e-6 {
            if q[i] < 0.0 {
                return None;
            }
        } else {
            let t = q[i] / p[i];
            if p[i] < 0.0 {
                if t > t1 {
                    return None;
                }
                if t > t0 {
                    t0 = t;
                }
            } else {
                if t < t0 {
                    return None;
                }
                if t < t1 {
                    t1 = t;
                }
            }
        }
    }

    Some((x0 + t0 * dx, y0 + t0 * dy, x0 + t1 * dx, y0 + t1 * dy))
}

/// Renders the entire `mdw-graph` UI onto `frame` and updates cached layout rects in `app`.
pub fn render(frame: &mut Frame, app: &mut AppState) {
    let full = frame.area();
    app.terminal_size = (full.width, full.height);

    let root_chunks = Layout::default()
        .direction(Direction::Vertical)
        .constraints([Constraint::Min(3), Constraint::Length(1)])
        .split(full);

    let main_area = root_chunks[0];
    let status_area = root_chunks[1];

    let (canvas_area, inspector_area) = if app.inspector.open && main_area.width >= 50 {
        let insp_w = ((main_area.width as u32 * 36) / 100).clamp(32, 54) as u16;
        let cols = Layout::default()
            .direction(Direction::Horizontal)
            .constraints([Constraint::Min(24), Constraint::Length(insp_w)])
            .split(main_area);
        (cols[0], cols[1])
    } else {
        (main_area, Rect::default())
    };

    app.canvas_area = canvas_area;
    app.inspector_area = inspector_area;

    render_graph_canvas(frame, app, canvas_area);

    if inspector_area.width > 0 && inspector_area.height > 0 {
        render_inspector(frame, app, inspector_area);
    }

    render_status_bar(frame, app, status_area);

    match &app.mode {
        Mode::Normal => {}
        Mode::Search {
            query,
            results,
            cursor,
        } => render_search_overlay(frame, app, main_area, query, results, *cursor),
        Mode::Query { input, .. } => render_query_overlay(frame, canvas_area, input),
        Mode::FilterDrawer { cursor } => render_filter_drawer(frame, app, main_area, *cursor),
        Mode::Help => render_help_overlay(frame, main_area),
    }
}

/// Renders a deterministic offscreen text snapshot of the UI for CLI `--snapshot` and tests.
pub fn render_snapshot_to_string(app: &mut AppState, width: u16, height: u16) -> String {
    let backend = TestBackend::new(width, height);
    let mut terminal = ratatui::Terminal::new(backend).expect("TestBackend terminal init");
    terminal
        .draw(|frame| render(frame, app))
        .expect("TestBackend draw");
    let buf = terminal.backend().buffer();
    let mut lines = Vec::with_capacity(height as usize);
    for y in 0..height {
        let mut row = String::with_capacity(width as usize);
        for x in 0..width {
            row.push_str(buf[(x, y)].symbol());
        }
        lines.push(row.trim_end().to_string());
    }
    lines.join("\n")
}

fn node_color(app: &AppState, node_id: NodeId) -> Color {
    for group in &app.graph.color_groups {
        if node_matches_query(&app.graph, node_id, &group.query) {
            let (r, g, b) = group.rgb;
            return Color::Rgb(r, g, b);
        }
    }
    let node = app.graph.node(node_id);
    match node.kind {
        NodeKind::Tag => Color::Green,
        NodeKind::Unresolved => Color::DarkGray,
        NodeKind::Attachment => Color::Yellow,
        NodeKind::Folder => Color::Blue,
        NodeKind::Note => {
            if app.filter.color_by_folder
                && let Some(ref folder) = node.top_folder
            {
                let idx = app
                    .graph
                    .folder_names
                    .iter()
                    .position(|f| f == folder)
                    .unwrap_or_else(|| stable_hash(folder));
                return FOLDER_PALETTE[idx % FOLDER_PALETTE.len()];
            }
            Color::Cyan
        }
    }
}

fn stable_hash(s: &str) -> usize {
    let mut h: u64 = 14_695_981_039_346_656_037;
    for b in s.as_bytes() {
        h ^= u64::from(*b);
        h = h.wrapping_mul(1_099_511_628_211);
    }
    h as usize
}

fn node_glyph(node: &Node, degree: usize, is_focus: bool) -> char {
    match node.kind {
        NodeKind::Tag => '#',
        NodeKind::Attachment => '◆',
        NodeKind::Folder => '▣',
        NodeKind::Unresolved => '◌',
        NodeKind::Note => {
            if is_focus || degree >= 5 {
                '◉'
            } else if degree == 0 {
                '○'
            } else {
                '●'
            }
        }
    }
}

fn render_graph_canvas(frame: &mut Frame, app: &AppState, area: Rect) {
    if area.width == 0 || area.height == 0 {
        return;
    }

    if app.visible.is_empty() {
        let msg = if !app.filter.query.is_empty() {
            format!("No nodes match query: {}", app.filter.query)
        } else {
            "No visible nodes in workspace".to_string()
        };
        let empty = Paragraph::new(Line::from(Span::styled(
            msg,
            Style::default().fg(Color::DarkGray),
        )));
        let y = area.y + area.height / 2;
        let x = area.x + area.width.saturating_sub(32) / 2;
        frame.render_widget(empty, Rect::new(x, y, area.width.saturating_sub(x - area.x), 1));
        return;
    }

    let focus_idx = app.hovered.or(app.selected);
    let dim_non_neighbors =
        focus_idx.is_some() && !(matches!(app.scope, GraphScope::Local { .. }) && app.hovered.is_none());
    let mut focus_neighbors: HashSet<VisibleIdx> = HashSet::new();
    if let Some(fidx) = focus_idx {
        focus_neighbors.insert(fidx);
        for edge in &app.visible.edges {
            if edge.source == fidx {
                focus_neighbors.insert(edge.target);
            } else if edge.target == fidx {
                focus_neighbors.insert(edge.source);
            }
        }
    }

    let bodies = app.sim.bodies();
    let mut canvas = BrailleCanvas::new(area.width, area.height);

    // Pass 1: edges (non-incident first, incident highlighted on top)
    for edge in &app.visible.edges {
        let Some(sb) = bodies.get(edge.source.0) else {
            continue;
        };
        let Some(tb) = bodies.get(edge.target.0) else {
            continue;
        };
        let incident = focus_idx.is_some_and(|f| edge.source == f || edge.target == f);
        let (x0, y0) = app
            .viewport
            .world_to_subpixel(sb.x, sb.y, area.width, area.height);
        let (x1, y1) = app
            .viewport
            .world_to_subpixel(tb.x, tb.y, area.width, area.height);

        let (color, prio) = if incident {
            (Color::LightCyan, 2)
        } else if dim_non_neighbors {
            (Color::DarkGray, 0)
        } else {
            (Color::Gray, 1)
        };
        canvas.draw_line(x0, y0, x1, y1, color, prio);
        if app.filter.show_arrows {
            canvas.draw_arrow(x0, y0, x1, y1, color, prio);
        }
    }

    let buf = frame.buffer_mut();
    canvas.render_to_buffer(area, buf);

    // Pass 2: node glyphs and collect screen positions
    let mut screen_pos: Vec<Option<(u16, u16)>> = vec![None; app.visible.len()];
    let mut occupied_nodes: HashSet<(u16, u16)> = HashSet::new();

    for (i, &node_id) in app.visible.nodes.iter().enumerate() {
        let Some(body) = bodies.get(i) else {
            continue;
        };
        let (cx, cy) = app
            .viewport
            .world_to_cell(body.x, body.y, area.width, area.height);
        let ix = cx.round() as i32;
        let iy = cy.round() as i32;
        if ix < 0 || iy < 0 || ix >= area.width as i32 || iy >= area.height as i32 {
            continue;
        }
        let ux = ix as u16;
        let uy = iy as u16;
        screen_pos[i] = Some((ux, uy));
        occupied_nodes.insert((ux, uy));

        let vidx = VisibleIdx(i);
        let is_selected = app.selected == Some(vidx);
        let is_hovered = app.hovered == Some(vidx);
        let is_neighbor = focus_neighbors.contains(&vidx);
        let node = app.graph.node(node_id);
        let degree = app.visible.degree.get(i).copied().unwrap_or(0);
        let glyph = node_glyph(node, degree, is_selected || is_hovered);

        let mut fg = node_color(app, node_id);
        let mut style = Style::default().fg(fg);
        if is_selected {
            style = Style::default()
                .fg(Color::White)
                .add_modifier(Modifier::BOLD);
        } else if is_hovered {
            style = Style::default()
                .fg(Color::Yellow)
                .add_modifier(Modifier::BOLD);
        } else if dim_non_neighbors && !is_neighbor {
            fg = Color::DarkGray;
            style = Style::default().fg(fg);
        }

        let cell = &mut buf[(area.x + ux, area.y + uy)];
        cell.set_char(glyph).set_style(style);
    }

    // Pass 3: greedy non-overlapping label placement (focused -> hovered -> neighbors -> top hubs)
    let mut candidates: Vec<(u8, usize, VisibleIdx)> = Vec::with_capacity(app.visible.len());
    for (i, pos) in screen_pos.iter().enumerate() {
        if pos.is_none() {
            continue;
        }
        let vidx = VisibleIdx(i);
        let degree = app.visible.degree.get(i).copied().unwrap_or(0);
        let tier = if app.selected == Some(vidx) {
            0
        } else if app.hovered == Some(vidx) {
            1
        } else if focus_neighbors.contains(&vidx) {
            2
        } else {
            3
        };
        candidates.push((tier, degree, vidx));
    }
    candidates.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| b.1.cmp(&a.1)));

    let mut placed: Vec<(u16, u16, u16)> = Vec::new();
    let max_labels = (area.width as usize * area.height as usize / 90).clamp(12, 80);
    let mut label_count = 0usize;

    for (tier, _, vidx) in candidates {
        if label_count >= max_labels && tier >= 3 {
            break;
        }
        let Some((nx, ny)) = screen_pos[vidx.0] else {
            continue;
        };
        let node = app.graph.node(app.visible.nodes[vidx.0]);
        let label = truncate_ellipsis(&node.title, 22);
        let label_len = label.chars().count() as u16;
        if label_len == 0 {
            continue;
        }

        let placements = [
            (nx.checked_add(2), Some(ny)),
            (nx.checked_sub(label_len + 1), Some(ny)),
            (nx.checked_sub(label_len / 2), ny.checked_add(1)),
            (nx.checked_sub(label_len / 2), ny.checked_sub(1)),
        ];

        for (opt_x, opt_y) in placements {
            let (Some(lx), Some(ly)) = (opt_x, opt_y) else {
                continue;
            };
            if ly >= area.height || lx + label_len > area.width {
                continue;
            }
            let lx_end = lx + label_len;
            let overlaps_label = placed
                .iter()
                .any(|&(py, px0, px1)| py == ly && lx < px1 + 1 && lx_end + 1 > px0);
            if overlaps_label {
                continue;
            }
            let overlaps_node = (lx..lx_end).any(|x| occupied_nodes.contains(&(x, ly)));
            if overlaps_node {
                continue;
            }

            let style = match tier {
                0 => Style::default()
                    .fg(Color::White)
                    .add_modifier(Modifier::BOLD),
                1 => Style::default()
                    .fg(Color::Yellow)
                    .add_modifier(Modifier::BOLD),
                2 => Style::default().fg(Color::Cyan),
                _ => {
                    if dim_non_neighbors {
                        Style::default().fg(Color::DarkGray)
                    } else {
                        Style::default().fg(Color::Gray)
                    }
                }
            };

            for (offset, ch) in label.chars().enumerate() {
                let cell = &mut buf[(area.x + lx + offset as u16, area.y + ly)];
                cell.set_char(ch).set_style(style);
            }
            placed.push((ly, lx, lx_end));
            label_count += 1;
            break;
        }
    }
}

fn render_inspector(frame: &mut Frame, app: &AppState, area: Rect) {
    let border_style = if app.inspector.focused {
        Style::default().fg(Color::Cyan)
    } else {
        Style::default().fg(Color::DarkGray)
    };
    let title = if app.inspector.focused {
        " Inspector [focused · Tab:section] "
    } else {
        " Inspector [i:focus] "
    };
    let block = Block::default()
        .borders(Borders::ALL)
        .border_style(border_style)
        .title(title);
    let inner = block.inner(area);
    frame.render_widget(block, area);

    if inner.width < 4 || inner.height < 4 {
        return;
    }

    let Some(node_id) = app.selected_node_id() else {
        let empty = Paragraph::new("Select a node to inspect\nits outline, links, and preview.")
            .style(Style::default().fg(Color::DarkGray))
            .wrap(Wrap { trim: true });
        frame.render_widget(empty, inner);
        return;
    };

    let node = app.graph.node(node_id);
    let links = app.inspector_links(node_id);
    let in_count = links
        .iter()
        .filter(|l| l.direction == LinkDirection::Incoming)
        .count();
    let out_count = links.len() - in_count;

    // Metadata block lines
    let mut meta_lines = Vec::new();
    let kind_icon = node_glyph(node, 1, false);
    meta_lines.push(Line::from(vec![
        Span::styled(
            format!("{kind_icon} "),
            Style::default().fg(node_color(app, node_id)),
        ),
        Span::styled(
            node.title.clone(),
            Style::default()
                .fg(Color::White)
                .add_modifier(Modifier::BOLD),
        ),
    ]));

    let subtitle = match &node.rel_path {
        Some(p) => p.to_string_lossy().replace('\\', "/"),
        None => format!("{:?}", node.kind).to_lowercase(),
    };
    meta_lines.push(Line::from(Span::styled(
        subtitle,
        Style::default().fg(Color::DarkGray),
    )));

    if !node.aliases.is_empty() {
        meta_lines.push(Line::from(vec![
            Span::styled("aliases: ", Style::default().fg(Color::DarkGray)),
            Span::styled(node.aliases.join(", "), Style::default().fg(Color::Gray)),
        ]));
    }
    if !node.tags.is_empty() {
        let tags_str = node
            .tags
            .iter()
            .map(|t| format!("#{t}"))
            .collect::<Vec<_>>()
            .join(" ");
        meta_lines.push(Line::from(Span::styled(
            tags_str,
            Style::default().fg(Color::Green),
        )));
    }

    let meta_height = (meta_lines.len() as u16).min(5);
    let chunks = Layout::default()
        .direction(Direction::Vertical)
        .constraints([
            Constraint::Length(meta_height),
            Constraint::Length(1),
            Constraint::Min(1),
        ])
        .split(inner);

    frame.render_widget(
        Paragraph::new(meta_lines).wrap(Wrap { trim: true }),
        chunks[0],
    );

    // Section tab header
    let tab_style = |active: bool| {
        if active {
            Style::default()
                .fg(Color::Black)
                .bg(Color::Cyan)
                .add_modifier(Modifier::BOLD)
        } else {
            Style::default().fg(Color::Gray)
        }
    };
    let tabs = Line::from(vec![
        Span::styled(
            format!(" Outline({}) ", node.headings.len()),
            tab_style(app.inspector.section == InspectorFocus::Outline),
        ),
        Span::raw(" "),
        Span::styled(
            format!(" Links({in_count}←/{out_count}→) "),
            tab_style(app.inspector.section == InspectorFocus::Links),
        ),
        Span::raw(" "),
        Span::styled(
            " Preview ",
            tab_style(app.inspector.section == InspectorFocus::Preview),
        ),
    ]);
    frame.render_widget(Paragraph::new(tabs), chunks[1]);

    // Active section content
    let body_area = chunks[2];
    match app.inspector.section {
        InspectorFocus::Outline => render_inspector_outline(frame, app, node, body_area),
        InspectorFocus::Links => render_inspector_links(frame, app, &links, body_area),
        InspectorFocus::Preview => render_inspector_preview(frame, app, body_area),
    }
}

fn render_inspector_outline(frame: &mut Frame, app: &AppState, node: &Node, area: Rect) {
    if node.headings.is_empty() {
        let msg = Paragraph::new(Line::from(Span::styled(
            "No headings in note",
            Style::default().fg(Color::DarkGray),
        )));
        frame.render_widget(msg, area);
        return;
    }

    let height = area.height as usize;
    let scroll = app
        .inspector
        .outline_cursor
        .saturating_sub(height.saturating_sub(1));
    let mut lines = Vec::new();
    for (idx, h) in node.headings.iter().enumerate().skip(scroll).take(height) {
        let is_cur = idx == app.inspector.outline_cursor;
        let indent = "  ".repeat(h.level.saturating_sub(1) as usize);
        let hashes = "#".repeat(h.level.max(1) as usize);
        let base_bg = if is_cur && app.inspector.focused {
            Color::DarkGray
        } else {
            Color::Reset
        };
        let marker = if is_cur { "▸" } else { " " };
        lines.push(Line::from(vec![
            Span::styled(
                format!("{marker}{indent}{hashes} "),
                Style::default()
                    .fg(heading_color(h.level))
                    .bg(base_bg)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::styled(
                h.text.clone(),
                Style::default().fg(Color::White).bg(base_bg),
            ),
            Span::styled(
                format!(" :{}", h.line),
                Style::default().fg(Color::DarkGray).bg(base_bg),
            ),
        ]));
    }
    frame.render_widget(Paragraph::new(lines), area);
}

fn render_inspector_links(
    frame: &mut Frame,
    app: &AppState,
    links: &[crate::app::InspectorLink],
    area: Rect,
) {
    if links.is_empty() {
        let msg = Paragraph::new(Line::from(Span::styled(
            "No incoming or outgoing links",
            Style::default().fg(Color::DarkGray),
        )));
        frame.render_widget(msg, area);
        return;
    }

    let height = area.height as usize;
    let scroll = app
        .inspector
        .link_cursor
        .saturating_sub(height.saturating_sub(1));
    let mut lines = Vec::new();
    for (idx, link) in links.iter().enumerate().skip(scroll).take(height) {
        let is_cur = idx == app.inspector.link_cursor;
        let target = app.graph.node(link.target);
        let base_bg = if is_cur && app.inspector.focused {
            Color::DarkGray
        } else {
            Color::Reset
        };
        let marker = if is_cur { "▸" } else { " " };
        let (arrow, arrow_color) = match link.direction {
            LinkDirection::Incoming => ("← ", Color::Green),
            LinkDirection::Outgoing => ("→ ", Color::Yellow),
        };
        let title_color = if target.kind == NodeKind::Unresolved {
            Color::DarkGray
        } else {
            Color::White
        };
        let mut spans = vec![
            Span::styled(marker, Style::default().fg(Color::Cyan).bg(base_bg)),
            Span::styled(arrow, Style::default().fg(arrow_color).bg(base_bg)),
            Span::styled(
                target.title.clone(),
                Style::default().fg(title_color).bg(base_bg),
            ),
        ];
        if let Some(line_no) = link.line {
            spans.push(Span::styled(
                format!(" :{line_no}"),
                Style::default().fg(Color::DarkGray).bg(base_bg),
            ));
        }
        lines.push(Line::from(spans));
    }
    frame.render_widget(Paragraph::new(lines), area);
}

fn render_inspector_preview(frame: &mut Frame, app: &AppState, area: Rect) {
    if let Some(ref err) = app.inspector.preview_error {
        let p = Paragraph::new(Line::from(Span::styled(
            format!("Preview error: {err}"),
            Style::default().fg(Color::Red),
        )))
        .wrap(Wrap { trim: true });
        frame.render_widget(p, area);
        return;
    }
    if app.inspector.preview_lines.is_empty() {
        let p = Paragraph::new(Line::from(Span::styled(
            "No Markdown preview available",
            Style::default().fg(Color::DarkGray),
        )));
        frame.render_widget(p, area);
        return;
    }

    let styled = style_markdown_lines(&app.inspector.preview_lines);
    let visible: Vec<Line<'static>> = styled
        .into_iter()
        .skip(app.inspector.preview_scroll)
        .take(area.height as usize)
        .collect();
    frame.render_widget(Paragraph::new(visible).wrap(Wrap { trim: false }), area);
}

fn heading_color(level: u8) -> Color {
    match level {
        1 => Color::Cyan,
        2 => Color::LightBlue,
        3 => Color::LightMagenta,
        _ => Color::LightGreen,
    }
}

/// Converts raw Markdown note lines into styled ratatui [`Line`]s for the inspector preview.
pub fn style_markdown_lines(lines: &[String]) -> Vec<Line<'static>> {
    let mut out = Vec::with_capacity(lines.len());
    let mut in_fence = false;
    let mut in_frontmatter = false;

    for (idx, raw) in lines.iter().enumerate() {
        let trimmed = raw.trim_start();

        // YAML frontmatter
        if idx == 0 && raw.trim() == "---" {
            in_frontmatter = true;
            out.push(Line::from(Span::styled(
                raw.clone(),
                Style::default().fg(Color::DarkGray),
            )));
            continue;
        }
        if in_frontmatter {
            if raw.trim() == "---" || raw.trim() == "..." {
                in_frontmatter = false;
            }
            out.push(Line::from(Span::styled(
                raw.clone(),
                Style::default().fg(Color::DarkGray),
            )));
            continue;
        }

        // Fenced code blocks
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_fence = !in_fence;
            out.push(Line::from(Span::styled(
                raw.clone(),
                Style::default().fg(Color::DarkGray),
            )));
            continue;
        }
        if in_fence {
            out.push(Line::from(Span::styled(
                raw.clone(),
                Style::default().fg(Color::Yellow),
            )));
            continue;
        }

        // ATX headings
        if let Some((level, rest)) = parse_atx_heading(trimmed) {
            let prefix = "#".repeat(level as usize);
            out.push(Line::from(vec![
                Span::styled(
                    format!("{prefix} "),
                    Style::default()
                        .fg(heading_color(level))
                        .add_modifier(Modifier::BOLD),
                ),
                Span::styled(
                    rest.to_string(),
                    Style::default()
                        .fg(heading_color(level))
                        .add_modifier(Modifier::BOLD),
                ),
            ]));
            continue;
        }

        // Blockquote
        if let Some(rest) = trimmed.strip_prefix("> ") {
            let mut spans = vec![Span::styled("│ ", Style::default().fg(Color::Cyan))];
            spans.extend(style_inline_markdown(rest, Style::default().fg(Color::Gray)));
            out.push(Line::from(spans));
            continue;
        }

        // Checkboxes and bullet lists
        let indent_len = raw.len() - trimmed.len();
        let indent = &raw[..indent_len];
        if let Some(rest) = trimmed
            .strip_prefix("- [x] ")
            .or_else(|| trimmed.strip_prefix("- [X] "))
            .or_else(|| trimmed.strip_prefix("* [x] "))
            .or_else(|| trimmed.strip_prefix("* [X] "))
        {
            let mut spans = vec![
                Span::raw(indent.to_string()),
                Span::styled(
                    "[x] ",
                    Style::default()
                        .fg(Color::Green)
                        .add_modifier(Modifier::BOLD),
                ),
            ];
            spans.extend(style_inline_markdown(
                rest,
                Style::default().fg(Color::DarkGray),
            ));
            out.push(Line::from(spans));
            continue;
        }
        if let Some(rest) = trimmed
            .strip_prefix("- [ ] ")
            .or_else(|| trimmed.strip_prefix("* [ ] "))
        {
            let mut spans = vec![
                Span::raw(indent.to_string()),
                Span::styled(
                    "[ ] ",
                    Style::default()
                        .fg(Color::Yellow)
                        .add_modifier(Modifier::BOLD),
                ),
            ];
            spans.extend(style_inline_markdown(rest, Style::default().fg(Color::White)));
            out.push(Line::from(spans));
            continue;
        }
        if let Some(rest) = trimmed
            .strip_prefix("- ")
            .or_else(|| trimmed.strip_prefix("* "))
            .or_else(|| trimmed.strip_prefix("+ "))
        {
            let mut spans = vec![
                Span::raw(indent.to_string()),
                Span::styled("• ", Style::default().fg(Color::Cyan)),
            ];
            spans.extend(style_inline_markdown(rest, Style::default().fg(Color::White)));
            out.push(Line::from(spans));
            continue;
        }

        out.push(Line::from(style_inline_markdown(
            raw,
            Style::default().fg(Color::Gray),
        )));
    }

    out
}

fn parse_atx_heading(trimmed: &str) -> Option<(u8, &str)> {
    let hashes = trimmed.bytes().take_while(|&b| b == b'#').count();
    if !(1..=6).contains(&hashes) {
        return None;
    }
    let rest = trimmed[hashes..].strip_prefix(' ')?;
    Some((hashes as u8, rest.trim()))
}

fn style_inline_markdown(text: &str, base: Style) -> Vec<Span<'static>> {
    let mut spans = Vec::new();
    let bytes = text.as_bytes();
    let mut i = 0usize;
    let mut seg_start = 0usize;

    while i < bytes.len() {
        // [[wikilink]]
        if bytes[i] == b'['
            && i + 1 < bytes.len()
            && bytes[i + 1] == b'['
            && let Some(end_rel) = text[i + 2..].find("]]")
        {
            if i > seg_start {
                spans.push(Span::styled(text[seg_start..i].to_string(), base));
            }
            let end = i + 2 + end_rel + 2;
            spans.push(Span::styled(
                text[i..end].to_string(),
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::UNDERLINED),
            ));
            i = end;
            seg_start = i;
            continue;
        }
        // `inline code`
        if bytes[i] == b'`'
            && let Some(end_rel) = text[i + 1..].find('`')
        {
            if i > seg_start {
                spans.push(Span::styled(text[seg_start..i].to_string(), base));
            }
            let end = i + 1 + end_rel + 1;
            spans.push(Span::styled(
                text[i..end].to_string(),
                Style::default().fg(Color::Yellow),
            ));
            i = end;
            seg_start = i;
            continue;
        }
        // #tag (preceded by start or whitespace)
        if bytes[i] == b'#'
            && (i == 0 || bytes[i - 1].is_ascii_whitespace())
            && i + 1 < bytes.len()
            && (bytes[i + 1].is_ascii_alphanumeric() || bytes[i + 1] == b'_')
        {
            let mut end = i + 1;
            while end < bytes.len()
                && (bytes[end].is_ascii_alphanumeric()
                    || matches!(bytes[end], b'-' | b'_' | b'/'))
            {
                end += 1;
            }
            if i > seg_start {
                spans.push(Span::styled(text[seg_start..i].to_string(), base));
            }
            spans.push(Span::styled(
                text[i..end].to_string(),
                Style::default().fg(Color::Green),
            ));
            i = end;
            seg_start = i;
            continue;
        }
        i += 1;
    }

    if seg_start < text.len() || spans.is_empty() {
        spans.push(Span::styled(text[seg_start..].to_string(), base));
    }
    spans
}

fn render_status_bar(frame: &mut Frame, app: &AppState, area: Rect) {
    let scope_badge = match app.scope {
        GraphScope::Global => "GLOBAL".to_string(),
        GraphScope::Local { depth, .. } => format!("LOCAL d={depth}"),
    };

    let mut left_spans = vec![
        Span::styled(
            " mdw-graph ",
            Style::default()
                .fg(Color::Black)
                .bg(Color::Cyan)
                .add_modifier(Modifier::BOLD),
        ),
        Span::raw(" "),
        Span::styled(
            scope_badge,
            Style::default()
                .fg(Color::Yellow)
                .add_modifier(Modifier::BOLD),
        ),
        Span::styled(
            format!(" · {}n/{}e", app.visible.len(), app.visible.edges.len()),
            Style::default().fg(Color::Gray),
        ),
    ];

    if app.ipc_connected {
        left_spans.push(Span::styled(
            " [NVIM]",
            Style::default()
                .fg(Color::Green)
                .add_modifier(Modifier::BOLD),
        ));
    }
    if app.sim.paused {
        left_spans.push(Span::styled(
            " [PAUSED]",
            Style::default().fg(Color::Magenta),
        ));
    }
    if !app.filter.query.is_empty() {
        left_spans.push(Span::styled(
            format!(" [Q:{}]", truncate_ellipsis(&app.filter.query, 18)),
            Style::default().fg(Color::LightBlue),
        ));
    }

    let right_text = if let Some(ref msg) = app.status_message {
        format!("  {msg}")
    } else {
        "  /:search F:query f:filter g:local [/]:depth Enter:inspect e/v/s/t:open ?:help q:quit"
            .to_string()
    };
    left_spans.push(Span::styled(
        right_text,
        Style::default().fg(Color::DarkGray),
    ));

    let bar = Paragraph::new(Line::from(left_spans));
    frame.render_widget(bar, area);
}

fn render_search_overlay(
    frame: &mut Frame,
    app: &AppState,
    area: Rect,
    query: &str,
    results: &[VisibleIdx],
    cursor: usize,
) {
    let popup = centered_rect(area, 64, 55, 36, 10);
    Clear.render(popup, frame.buffer_mut());

    let block = Block::default()
        .borders(Borders::ALL)
        .border_style(Style::default().fg(Color::Cyan))
        .title(" Search Notes [/] ");
    let inner = block.inner(popup);
    frame.render_widget(block, popup);

    let chunks = Layout::default()
        .direction(Direction::Vertical)
        .constraints([Constraint::Length(1), Constraint::Min(1)])
        .split(inner);

    let prompt = Paragraph::new(Line::from(vec![
        Span::styled("/ ", Style::default().fg(Color::Cyan)),
        Span::styled(query.to_string(), Style::default().fg(Color::White)),
        Span::styled("█", Style::default().fg(Color::Cyan)),
    ]));
    frame.render_widget(prompt, chunks[0]);

    let list_h = chunks[1].height as usize;
    let scroll = cursor.saturating_sub(list_h.saturating_sub(1));
    let mut lines = Vec::new();
    for (idx, &vidx) in results.iter().enumerate().skip(scroll).take(list_h) {
        let node_id = app.visible.nodes[vidx.0];
        let node = app.graph.node(node_id);
        let is_cur = idx == cursor;
        let bg = if is_cur {
            Color::DarkGray
        } else {
            Color::Reset
        };
        let marker = if is_cur { "▸ " } else { "  " };
        let mut hint = node
            .rel_path
            .as_ref()
            .map(|p| p.to_string_lossy().replace('\\', "/"))
            .unwrap_or_else(|| node.key.clone());
        if !node.aliases.is_empty() {
            hint.push_str(&format!(" · {}", node.aliases.join(", ")));
        }
        if !node.tags.is_empty() {
            hint.push_str(&format!(" #{}", node.tags.join(" #")));
        }

        lines.push(Line::from(vec![
            Span::styled(marker, Style::default().fg(Color::Cyan).bg(bg)),
            Span::styled(
                format!("{} ", node_glyph(node, 1, false)),
                Style::default().fg(node_color(app, node_id)).bg(bg),
            ),
            Span::styled(
                node.title.clone(),
                Style::default()
                    .fg(Color::White)
                    .bg(bg)
                    .add_modifier(if is_cur {
                        Modifier::BOLD
                    } else {
                        Modifier::empty()
                    }),
            ),
            Span::styled(
                format!("  {}", truncate_ellipsis(&hint, 32)),
                Style::default().fg(Color::DarkGray).bg(bg),
            ),
        ]));
    }
    if lines.is_empty() {
        lines.push(Line::from(Span::styled(
            "  No matching nodes",
            Style::default().fg(Color::DarkGray),
        )));
    }
    frame.render_widget(Paragraph::new(lines), chunks[1]);
}

fn render_query_overlay(frame: &mut Frame, area: Rect, input: &str) {
    let w = area.width.clamp(28, 68);
    let rect = Rect::new(
        area.x + area.width.saturating_sub(w) / 2,
        area.y + 1,
        w.min(area.width),
        4.min(area.height),
    );
    Clear.render(rect, frame.buffer_mut());
    let block = Block::default()
        .borders(Borders::ALL)
        .border_style(Style::default().fg(Color::Yellow))
        .title(" Live Filter Query [F] ");
    let inner = block.inner(rect);
    frame.render_widget(block, rect);

    let lines = vec![
        Line::from(vec![
            Span::styled("query: ", Style::default().fg(Color::Yellow)),
            Span::styled(input.to_string(), Style::default().fg(Color::White)),
            Span::styled("█", Style::default().fg(Color::Yellow)),
        ]),
        Line::from(Span::styled(
            "operators: tag:  path:  file:  alias:   Enter:apply  Esc:cancel",
            Style::default().fg(Color::DarkGray),
        )),
    ];
    frame.render_widget(Paragraph::new(lines), inner);
}

fn render_filter_drawer(frame: &mut Frame, app: &AppState, area: Rect, cursor: usize) {
    let popup = centered_rect(area, 40, 45, 30, (FILTER_ITEMS.len() as u16) + 4);
    Clear.render(popup, frame.buffer_mut());
    let block = Block::default()
        .borders(Borders::ALL)
        .border_style(Style::default().fg(Color::Cyan))
        .title(" Filters [f] ");
    let inner = block.inner(popup);
    frame.render_widget(block, popup);

    let mut lines = Vec::new();
    for (idx, label) in FILTER_ITEMS.iter().enumerate() {
        let enabled = app.filter_item_enabled(idx);
        let is_cur = idx == cursor;
        let bg = if is_cur {
            Color::DarkGray
        } else {
            Color::Reset
        };
        let box_str = if enabled { "[x]" } else { "[ ]" };
        lines.push(Line::from(vec![
            Span::styled(
                if is_cur { "▸ " } else { "  " },
                Style::default().fg(Color::Cyan).bg(bg),
            ),
            Span::styled(
                format!("{box_str} "),
                Style::default()
                    .fg(if enabled { Color::Green } else { Color::DarkGray })
                    .bg(bg),
            ),
            Span::styled(
                (*label).to_string(),
                Style::default().fg(Color::White).bg(bg),
            ),
        ]));
    }
    lines.push(Line::from(Span::styled(
        "Space/Enter:toggle  [/]:depth  Esc:close",
        Style::default().fg(Color::DarkGray),
    )));
    frame.render_widget(Paragraph::new(lines), inner);
}

fn render_help_overlay(frame: &mut Frame, area: Rect) {
    let popup = centered_rect(area, 64, 72, 46, 19);
    Clear.render(popup, frame.buffer_mut());
    let block = Block::default()
        .borders(Borders::ALL)
        .border_style(Style::default().fg(Color::Cyan))
        .title(" mdw-graph Keybindings [?] ");
    let inner = block.inner(popup);
    frame.render_widget(block, popup);

    let rows = [
        ("Navigation", "h/j/k/l: pan · Arrows or H/J/K/L: spatial move · Tab/S-Tab: cycle"),
        ("Camera", "+ / -: zoom · 0: fit view · Mouse: drag/pan/scroll"),
        ("Open (Neovim)", "e / o: edit · v: vsplit · s: split · t: tab"),
        ("Inspector", "Enter / I: toggle · i: focus · Tab: Outline/Links/Preview"),
        ("Outline/Links", "j/k: move · Enter: jump heading / focus link · e/v/s/t: open"),
        ("Local Graph", "g: toggle local graph · [ / ]: adjust depth (1..5)"),
        ("Search/Filter", "/: fuzzy search · F: live query (tag: path: file: alias:) · f: filters"),
        ("Simulation", "Space: pause · r: reheat · R: rescan workspace"),
        ("General", "?: toggle help · Esc: back/unfocus · q / Ctrl-c: quit"),
    ];

    let lines: Vec<Line<'static>> = rows
        .iter()
        .map(|(k, v)| {
            Line::from(vec![
                Span::styled(
                    format!("{k:<15}"),
                    Style::default()
                        .fg(Color::Cyan)
                        .add_modifier(Modifier::BOLD),
                ),
                Span::styled((*v).to_string(), Style::default().fg(Color::White)),
            ])
        })
        .collect();

    frame.render_widget(Paragraph::new(lines).wrap(Wrap { trim: true }), inner);
}

fn centered_rect(
    area: Rect,
    pct_x: u16,
    pct_y: u16,
    min_w: u16,
    min_h: u16,
) -> Rect {
    let w = ((area.width as u32 * pct_x as u32) / 100)
        .max(min_w as u32)
        .min(area.width as u32) as u16;
    let h = ((area.height as u32 * pct_y as u32) / 100)
        .max(min_h as u32)
        .min(area.height as u32) as u16;
    Rect::new(
        area.x + area.width.saturating_sub(w) / 2,
        area.y + area.height.saturating_sub(h) / 2,
        w,
        h,
    )
}

fn truncate_ellipsis(s: &str, max_chars: usize) -> String {
    let count = s.chars().count();
    if count <= max_chars {
        return s.to_string();
    }
    let mut out: String = s.chars().take(max_chars.saturating_sub(1)).collect();
    out.push('…');
    out
}

#[cfg(test)]
mod tests {
    use std::fs;

    use tempfile::tempdir;

    use super::*;
    use crate::app::{Action, AppInit};
    use crate::scan::{ScanOptions, scan_workspace};

    #[test]
    fn braille_canvas_draws_clipped_lines_and_arrows() {
        let mut canvas = BrailleCanvas::new(10, 5);
        // Line extends way outside canvas; Liang-Barsky clips cleanly
        canvas.draw_line(-20.0, -20.0, 40.0, 40.0, Color::Cyan, 1);
        canvas.draw_arrow(2.0, 2.0, 18.0, 18.0, Color::LightCyan, 2);

        let mut non_empty = 0;
        for y in 0..5 {
            for x in 0..10 {
                if let Some((ch, _)) = canvas.cell_char(x, y) {
                    assert!(('\u{2800}'..='\u{28FF}').contains(&ch));
                    non_empty += 1;
                }
            }
        }
        assert!(non_empty >= 3);
    }

    #[test]
    fn markdown_preview_styles_headings_tasks_code_and_wikilinks() {
        let raw: Vec<String> = [
            "---",
            "title: Demo",
            "---",
            "# Heading One",
            "- [x] Done task with [[Target]]",
            "- [ ] Open task #rust",
            "```rust",
            "# not a heading",
            "```",
        ]
        .iter()
        .map(|s| (*s).to_string())
        .collect();

        let styled = style_markdown_lines(&raw);
        assert_eq!(styled.len(), raw.len());
        // Heading is bold Cyan
        assert_eq!(styled[3].spans[0].style.fg, Some(Color::Cyan));
        // Checked task has green [x] and cyan [[Target]]
        assert_eq!(styled[4].spans[1].style.fg, Some(Color::Green));
        assert!(
            styled[4]
                .spans
                .iter()
                .any(|s| s.content == "[[Target]]" && s.style.fg == Some(Color::Cyan))
        );
        // Unchecked task has #rust tag in Green
        assert!(
            styled[5]
                .spans
                .iter()
                .any(|s| s.content == "#rust" && s.style.fg == Some(Color::Green))
        );
        // Code block interior is Yellow, NOT parsed as ATX heading
        assert_eq!(styled[7].spans[0].style.fg, Some(Color::Yellow));
    }

    #[test]
    fn snapshot_renders_graph_and_inspector_outline() {
        let dir = tempdir().unwrap();
        fs::write(
            dir.path().join("Home.md"),
            "# Overview\n\nSee [[Notes]].\n\n## Architecture\n\n- [x] Ready #docs\n",
        )
        .unwrap();
        fs::write(dir.path().join("Notes.md"), "# Notes\n\nBack to [[Home]].\n").unwrap();

        let scan = scan_workspace(dir.path(), &ScanOptions::default()).unwrap();
        let mut app = AppState::new(
            scan,
            AppInit {
                select: Some("Home.md".to_string()),
                ipc_connected: true,
                ..AppInit::default()
            },
        );
        app.prewarm_and_fit(60, 100, 30);
        app.reduce(Action::ToggleInspectorFocus);

        let snap = render_snapshot_to_string(&mut app, 100, 30);
        assert!(snap.contains("mdw-graph"));
        assert!(snap.contains("[NVIM]"));
        assert!(snap.contains("Inspector"));
        assert!(snap.contains("Outline(2)"));
        assert!(snap.contains("Architecture"));
    }
}
