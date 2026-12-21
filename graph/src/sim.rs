//! Deterministic Barnes-Hut grid-pyramid force-directed graph simulation.

use std::collections::HashMap;

use crate::model::{NodeId, VisibleGraph, VisibleIdx};

/// Golden angle in radians (`pi * (3 - sqrt(5))`) for deterministic spiral seeding.
const GOLDEN_ANGLE: f32 = 2.399_963_2;

/// Simulation body in world space.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Body {
    pub x: f32,
    pub y: f32,
    pub vx: f32,
    pub vy: f32,
    pub degree: f32,
}

/// Spring link between two body indices.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Link {
    pub source: u32,
    pub target: u32,
    pub bias: f32,
}

/// Configurable force parameters.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Forces {
    pub center: f32,
    pub link_strength: f32,
    pub link_distance: f32,
    /// Negative charge repulsion strength.
    pub repel: f32,
}

impl Default for Forces {
    fn default() -> Self {
        Self {
            center: 0.1,
            link_strength: 1.0,
            link_distance: 250.0,
            repel: -1000.0,
        }
    }
}

/// Per-tick `alpha` decay constant: `1 - 0.001 ** (1 / 300)`.
pub fn alpha_decay() -> f64 {
    1.0 - 0.001f64.powf(1.0 / 300.0)
}

/// Computes per-body degrees and per-link bias weights.
pub fn init(bodies: &mut [Body], links: &mut [Link]) {
    for b in bodies.iter_mut() {
        b.degree = 0.0;
    }
    let n = bodies.len();
    for l in links.iter() {
        let (s, t) = (l.source as usize, l.target as usize);
        if s < n && t < n {
            bodies[s].degree += 1.0;
            bodies[t].degree += 1.0;
        }
    }
    for l in links.iter_mut() {
        let (s, t) = (l.source as usize, l.target as usize);
        if s < n && t < n {
            let sd = bodies[s].degree;
            let denom = sd + bodies[t].degree;
            l.bias = if denom > 0.0 { sd / denom } else { 0.5 };
        } else {
            l.bias = 0.5;
        }
    }
}

/// Applies velocity damping and integrates body positions.
pub fn complete(bodies: &mut [Body], damping: f32) {
    for b in bodies.iter_mut() {
        b.vx *= damping;
        b.vy *= damping;
        b.x += b.vx;
        b.y += b.vy;
    }
}

#[derive(Clone, Copy, Default)]
struct Cell {
    x: f32,
    y: f32,
    n: i32,
}

struct Grid<'a> {
    bodies: &'a mut [Body],
    next: Vec<i32>,
    head: Vec<i32>,
    cells: Vec<Cell>,
    finest: i32,
    strength: f32,
    theta2: f32,
    collide: f32,
    radius: f32,
}

impl Grid<'_> {
    fn charge(
        &mut self,
        mut dim: i32,
        mut base: i32,
        node: usize,
        mut xi: i32,
        mut yi: i32,
        mut size: f32,
    ) {
        let mut cell = self.cells[(base + xi * dim + yi) as usize];
        if cell.n == 0 {
            return;
        }
        loop {
            let limit = size * size / self.theta2;
            let count = cell.n as f32;
            let b = self.bodies[node];
            let dx = cell.x / count - b.x;
            let dy = cell.y / count - b.y;
            let dist = dx * dx + dy * dy;

            if !(limit >= dist || limit.is_nan() || dist.is_nan()) {
                let fx = if dx == 0.0 { 0.5 } else { dx };
                let fy = if dy == 0.0 { 0.5 } else { dy };
                let mut d = if dx == 0.0 { dist + 0.25 } else { dist };
                d = if dy == 0.0 { d + 0.25 } else { d };
                if !(d >= 30.0 || d.is_nan()) {
                    d = (d * 30.0).sqrt();
                }
                let f = self.strength * count / d;
                let me = &mut self.bodies[node];
                me.vx += fx * f;
                me.vy += fy * f;
                return;
            }

            if self.finest <= dim {
                let mut j = self.head[(xi * dim + yi) as usize];
                while j != -1 {
                    let ju = j as usize;
                    if ju != node {
                        let o = self.bodies[ju];
                        let raw_ox = o.x - b.x;
                        let raw_oy = o.y - b.y;
                        let raw_d2 = raw_ox * raw_ox + raw_oy * raw_oy;
                        let (ox, oy, d2) = if raw_d2 == 0.0 {
                            let sign = if node < ju { 1.0 } else { -1.0 };
                            let jx = sign * 0.5;
                            let jy = if node.wrapping_add(ju) & 1 == 0 {
                                sign * 0.5
                            } else {
                                -sign * 0.5
                            };
                            (jx, jy, jx * jx + jy * jy)
                        } else {
                            (raw_ox, raw_oy, raw_d2)
                        };
                        let d_eff = if d2 < 30.0 {
                            (d2 * 30.0).sqrt().max(1.0)
                        } else {
                            d2
                        };
                        let f = self.strength / d_eff;
                        let me = &mut self.bodies[node];
                        me.vx += ox * f;
                        me.vy += oy * f;
                    }
                    j = self.next[ju];
                }
                return;
            }

            let child = dim << 1;
            base -= (dim * child) << 1;
            let x2 = xi << 1;
            let y2 = yi << 1;
            size *= 0.5;
            self.charge(child, base, node, x2, y2, size);
            self.charge(child, base, node, x2 | 1, y2, size);
            self.charge(child, base, node, x2, y2 | 1, size);
            dim = child;
            xi = x2 | 1;
            yi = y2 | 1;
            cell = self.cells[(base + xi * dim + yi) as usize];
            if cell.n == 0 {
                return;
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn collide(
        &mut self,
        mut dim: i32,
        mut base: i32,
        node: usize,
        px: f32,
        py: f32,
        mut xi: i32,
        mut yi: i32,
        mut min_x: f32,
        mut min_y: f32,
        max_x: f32,
        max_y: f32,
    ) {
        if self.cells[(base + xi * dim + yi) as usize].n == 0 {
            return;
        }
        let reach = self.radius + self.radius;
        loop {
            if py - reach > max_y || reach + py < min_y || reach + px < min_x || px - reach > max_x
            {
                return;
            }
            if self.finest <= dim {
                break;
            }
            let child = dim << 1;
            base -= (dim * child) << 1;
            let x2 = xi << 1;
            let y2 = yi << 1;
            let mid_x = (min_x + max_x) * 0.5;
            let mid_y = (min_y + max_y) * 0.5;
            self.collide(
                child, base, node, px, py, x2, y2, min_x, min_y, mid_x, mid_y,
            );
            self.collide(
                child,
                base,
                node,
                px,
                py,
                x2 | 1,
                y2,
                mid_x,
                min_y,
                max_x,
                mid_y,
            );
            self.collide(
                child,
                base,
                node,
                px,
                py,
                x2,
                y2 | 1,
                min_x,
                mid_y,
                mid_x,
                max_y,
            );
            xi = x2 | 1;
            yi = y2 | 1;
            min_x = mid_x;
            min_y = mid_y;
            dim = child;
            if self.cells[(base + xi * dim + yi) as usize].n == 0 {
                return;
            }
        }

        let reach2 = reach * reach;
        let mut j = self.head[(dim * xi + yi) as usize];
        while j != -1 {
            let k = j as usize;
            j = self.next[k];
            if k <= node {
                continue;
            }
            let o = self.bodies[k];
            let dx = px - o.x - o.vx;
            let dy = py - o.y - o.vy;
            let d2 = dx * dx + dy * dy;
            if d2 >= reach2 || d2.is_nan() || reach2.is_nan() || d2 <= 0.0 {
                continue;
            }
            let d = d2.sqrt();
            let w = self.collide * ((reach - d) / d) * 0.5;
            let (wx, wy) = (dx * w, dy * w);
            let me = &mut self.bodies[node];
            me.vx += wx;
            me.vy += wy;
            let other = &mut self.bodies[k];
            other.vx -= wx;
            other.vy -= wy;
        }
    }
}

/// Grid-pyramid Barnes-Hut many-body repulsion and pairwise collision.
pub fn many_body(bodies: &mut [Body], strength: f32, theta: f32, collide: f32) {
    let n = bodies.len() as i32;
    if n < 2 {
        return;
    }

    let mut side = 1i32;
    let mut s;
    loop {
        s = side;
        side = s << 1;
        if s.wrapping_mul(s) >= n {
            break;
        }
    }
    let mut dim = s >> 1;

    let (mut min_x, mut max_x, mut min_y, mut max_y) =
        (bodies[0].x, bodies[0].x, bodies[0].y, bodies[0].y);
    for b in &bodies[1..] {
        min_x = min_x.min(b.x);
        max_x = max_x.max(b.x);
        min_y = min_y.min(b.y);
        max_y = max_y.max(b.y);
    }

    let w = max_x - min_x;
    let h = max_y - min_y;
    let cell_w = {
        let v = w / dim as f32;
        if v == 0.0 || !v.is_finite() { 1.0 } else { v }
    };
    let cell_h = {
        let v = h / dim as f32;
        if v == 0.0 || !v.is_finite() { 1.0 } else { v }
    };

    let mut total = 0usize;
    let mut d = dim;
    loop {
        total += (d * d) as usize;
        if d < 2 {
            break;
        }
        let next = d >> 1;
        if d < 4 {
            total += (next * next) as usize;
            break;
        }
        d = next;
    }

    let mut cells = vec![Cell::default(); total];
    let finest = dim;
    let last = dim - 1;
    let mut next = vec![-1i32; n as usize];
    let mut head = vec![-1i32; (dim * dim) as usize];

    for (i, b) in bodies.iter().enumerate() {
        let row = (((b.x - min_x) / cell_w).floor() as i32).clamp(0, last);
        let col = (((b.y - min_y) / cell_h).floor() as i32).clamp(0, last);
        let idx = (row * dim + col) as usize;
        next[i] = head[idx];
        head[idx] = i as i32;
        let c = &mut cells[idx];
        c.x += b.x;
        c.y += b.y;
        c.n += 1;
    }

    let mut base = 0i32;
    if dim >= 2 {
        loop {
            let size = dim;
            let from_level = base;
            base += size * size;
            dim = ((size as u32) >> 1) as i32;
            if dim != 0 {
                let mut row_start = from_level;
                let mut out = base;
                for _ in 0..dim {
                    let mut a = row_start;
                    for o in out..(out + dim) {
                        let b = a + size;
                        let (c0, c1, c2, c3) = (
                            cells[a as usize],
                            cells[b as usize],
                            cells[a as usize + 1],
                            cells[b as usize + 1],
                        );
                        let p = &mut cells[o as usize];
                        p.n = c0.n + c1.n + c2.n + c3.n;
                        p.x = c0.x + c1.x + c2.x + c3.x;
                        p.y = c0.y + c1.y + c2.y + c3.y;
                        a += 2;
                    }
                    row_start += size * 2;
                    out += dim;
                }
            }
            if (size as u32) < 4 {
                break;
            }
        }
    }

    let span = w.max(h);
    let mut grid = Grid {
        bodies,
        next,
        head,
        cells,
        finest,
        strength,
        theta2: theta * theta,
        collide,
        radius: 60.0,
    };

    for i in 0..n as usize {
        grid.charge(dim, base, i, 0, 0, span);
    }
    for i in 0..n as usize {
        let b = grid.bodies[i];
        grid.collide(
            dim,
            base,
            i,
            b.x + b.vx,
            b.y + b.vy,
            0,
            0,
            min_x,
            min_y,
            max_x,
            max_y,
        );
    }
}

/// Applies centering, spring link forces, and Barnes-Hut many-body repulsion/collision.
#[allow(clippy::too_many_arguments)]
pub fn simulate(
    bodies: &mut [Body],
    links: &[Link],
    alpha: f32,
    center: f32,
    link_strength: f32,
    link_distance: f32,
    repel: f32,
    theta: f32,
    collide: f32,
) {
    let c = alpha * center;
    for b in bodies.iter_mut() {
        b.vx -= c * b.x;
        b.vy -= c * b.y;
    }

    let k = alpha * link_strength;
    let n = bodies.len();
    for l in links {
        let (si, ti) = (l.source as usize, l.target as usize);
        if si >= n || ti >= n || si == ti {
            continue;
        }
        let (t, s) = (bodies[ti], bodies[si]);
        let dx = {
            let v = t.vx + t.x - s.x - s.vx;
            if v == 0.0 { 0.1 } else { v }
        };
        let dy = {
            let v = t.y + t.vy - s.y - s.vy;
            if v == 0.0 { 0.1 } else { v }
        };
        let d = (dx * dx + dy * dy).sqrt();
        let min_degree = s.degree.min(t.degree).max(1.0);
        let f = k * ((d - link_distance) / d) / min_degree;
        let (fx, fy) = (dx * f, dy * f);

        let tb = &mut bodies[ti];
        tb.vx = t.vx - l.bias * fx;
        tb.vy = t.vy - l.bias * fy;
        let sb = &mut bodies[si];
        let r = 1.0 - l.bias;
        sb.vx += r * fx;
        sb.vy += r * fy;
    }

    many_body(bodies, alpha * repel, theta, collide);
}

/// Runs one tick with standard constants (`theta = 0.9`, `collide = 0.5`, `damping = 0.6`).
pub fn step(bodies: &mut [Body], links: &[Link], alpha: f32, f: &Forces) {
    simulate(
        bodies,
        links,
        alpha,
        f.center,
        f.link_strength,
        f.link_distance,
        f.repel,
        0.9,
        0.5,
    );
    complete(bodies, 0.6);
}

/// Stateful synchronous force-directed simulation for a [`VisibleGraph`].
#[derive(Clone, Debug)]
pub struct Simulation {
    pub forces: Forces,
    pub alpha: f64,
    pub alpha_min: f64,
    pub alpha_target: f64,
    pub paused: bool,
    node_ids: Vec<NodeId>,
    bodies: Vec<Body>,
    links: Vec<Link>,
    pinned: Vec<Option<(f32, f32)>>,
}

impl Simulation {
    /// Builds a simulation from a [`VisibleGraph`], preserving valid prior positions and
    /// seeding new nodes on a deterministic golden-angle spiral.
    pub fn from_visible(
        visible: &VisibleGraph,
        prev_positions: &HashMap<NodeId, (f32, f32)>,
        forces: Forces,
    ) -> Self {
        let n = visible.nodes.len();
        let mut bodies = Vec::with_capacity(n);
        let mut any_new = false;

        for (i, &id) in visible.nodes.iter().enumerate() {
            let (x, y) = match prev_positions.get(&id).copied() {
                Some((px, py)) if px.is_finite() && py.is_finite() => (px, py),
                _ => {
                    any_new = true;
                    let r = 12.0 * (i as f32 + 1.0).sqrt();
                    let angle = i as f32 * GOLDEN_ANGLE;
                    (r * angle.cos(), r * angle.sin())
                }
            };
            bodies.push(Body {
                x,
                y,
                vx: 0.0,
                vy: 0.0,
                degree: 0.0,
            });
        }

        let mut links = Vec::with_capacity(visible.edges.len());
        for edge in &visible.edges {
            let (s, t) = (edge.source.0, edge.target.0);
            if s < n && t < n && s != t {
                links.push(Link {
                    source: s as u32,
                    target: t as u32,
                    bias: 0.0,
                });
            }
        }

        init(&mut bodies, &mut links);

        let graph_changed = any_new || prev_positions.len() != n;
        let alpha = if graph_changed { 1.0 } else { 0.5 };

        Self {
            forces,
            alpha,
            alpha_min: 0.001,
            alpha_target: 0.0,
            paused: false,
            node_ids: visible.nodes.clone(),
            bodies,
            links,
            pinned: vec![None; n],
        }
    }

    /// Executes a single physics tick. Returns `false` if paused, empty, or settled.
    pub fn step_once(&mut self) -> bool {
        if self.paused || self.bodies.is_empty() || self.alpha <= self.alpha_min {
            return false;
        }

        step(&mut self.bodies, &self.links, self.alpha as f32, &self.forces);

        for (body, pin) in self.bodies.iter_mut().zip(&self.pinned) {
            if let Some((px, py)) = *pin {
                body.x = px;
                body.y = py;
                body.vx = 0.0;
                body.vy = 0.0;
            }
            if !body.x.is_finite() {
                body.x = 0.0;
            }
            if !body.y.is_finite() {
                body.y = 0.0;
            }
            if !body.vx.is_finite() {
                body.vx = 0.0;
            }
            if !body.vy.is_finite() {
                body.vy = 0.0;
            }
        }

        self.alpha += (self.alpha_target - self.alpha) * alpha_decay();
        true
    }

    /// Steps up to `max_ticks` while active, returning the number of ticks executed.
    pub fn prewarm(&mut self, max_ticks: usize) -> usize {
        let mut executed = 0;
        while executed < max_ticks && self.step_once() {
            executed += 1;
        }
        executed
    }

    /// Raises `alpha` to at least the requested value without changing `paused`.
    pub fn reheat(&mut self, alpha: f64) {
        if alpha.is_finite() {
            self.alpha = self.alpha.max(alpha);
        }
    }

    /// Toggles the simulation pause flag.
    pub fn toggle_pause(&mut self) {
        self.paused = !self.paused;
    }

    /// Pins a node at `Some((x, y))` or unpins it with `None`.
    pub fn set_pin(&mut self, idx: VisibleIdx, pos: Option<(f32, f32)>) {
        if idx.0 >= self.bodies.len() {
            return;
        }
        match pos {
            Some((x, y)) if x.is_finite() && y.is_finite() => {
                self.pinned[idx.0] = Some((x, y));
                let b = &mut self.bodies[idx.0];
                b.x = x;
                b.y = y;
                b.vx = 0.0;
                b.vy = 0.0;
                self.alpha = self.alpha.max(0.3);
            }
            Some(_) => {}
            None => self.pinned[idx.0] = None,
        }
    }

    pub fn bodies(&self) -> &[Body] {
        &self.bodies
    }

    pub fn body(&self, idx: VisibleIdx) -> Body {
        self.bodies[idx.0]
    }

    pub fn node_ids(&self) -> &[NodeId] {
        &self.node_ids
    }

    /// Captures current `(x, y)` coordinates keyed by [`NodeId`].
    pub fn snapshot_positions(&self) -> HashMap<NodeId, (f32, f32)> {
        self.node_ids
            .iter()
            .zip(&self.bodies)
            .map(|(&id, b)| (id, (b.x, b.y)))
            .collect()
    }

    /// Returns `(min_x, min_y, max_x, max_y)` over all bodies, or `None` if empty.
    pub fn bounds(&self) -> Option<(f32, f32, f32, f32)> {
        let first = self.bodies.first()?;
        let (mut min_x, mut max_x) = (first.x, first.x);
        let (mut min_y, mut max_y) = (first.y, first.y);
        for b in &self.bodies[1..] {
            min_x = min_x.min(b.x);
            max_x = max_x.max(b.x);
            min_y = min_y.min(b.y);
            max_y = max_y.max(b.y);
        }
        Some((min_x, min_y, max_x, max_y))
    }

    /// Returns `true` when the graph is empty or `alpha <= alpha_min`.
    pub fn is_settled(&self) -> bool {
        self.bodies.is_empty() || self.alpha <= self.alpha_min
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{EdgeKind, VisibleEdge};

    fn make_visible(num_nodes: usize, edges: &[(usize, usize)]) -> VisibleGraph {
        let nodes: Vec<NodeId> = (0..num_nodes).map(NodeId).collect();
        let index_of = nodes
            .iter()
            .enumerate()
            .map(|(i, &id)| (id, VisibleIdx(i)))
            .collect();
        let mut degree = vec![0usize; num_nodes];
        let mut visible_edges = Vec::with_capacity(edges.len());
        for &(s, t) in edges {
            degree[s] += 1;
            degree[t] += 1;
            visible_edges.push(VisibleEdge {
                source: VisibleIdx(s),
                target: VisibleIdx(t),
                kind: EdgeKind::Wikilink,
            });
        }
        VisibleGraph {
            nodes,
            edges: visible_edges,
            degree,
            index_of,
            local_weights: None,
        }
    }

    fn dist(a: Body, b: Body) -> f32 {
        ((a.x - b.x).powi(2) + (a.y - b.y).powi(2)).sqrt()
    }

    #[test]
    fn connected_pair_converges_near_link_distance() {
        let visible = make_visible(2, &[(0, 1)]);
        let forces = Forces {
            center: 0.02,
            link_strength: 1.0,
            link_distance: 250.0,
            repel: -1000.0,
        };
        let mut sim = Simulation::from_visible(&visible, &HashMap::new(), forces);
        sim.prewarm(400);
        assert!(sim.is_settled());

        let d = dist(sim.body(VisibleIdx(0)), sim.body(VisibleIdx(1)));
        assert!(d.is_finite());
        assert!((d - forces.link_distance).abs() < 40.0, "got {d}");
    }

    #[test]
    fn disconnected_pair_repels_apart() {
        let visible = make_visible(2, &[]);
        let prev = HashMap::from([(NodeId(0), (-5.0, 0.0)), (NodeId(1), (5.0, 0.0))]);
        let forces = Forces {
            center: 0.01,
            ..Forces::default()
        };
        let mut sim = Simulation::from_visible(&visible, &prev, forces);
        let initial_d = dist(sim.body(VisibleIdx(0)), sim.body(VisibleIdx(1)));
        sim.prewarm(120);
        let final_d = dist(sim.body(VisibleIdx(0)), sim.body(VisibleIdx(1)));
        assert!(final_d.is_finite() && final_d > initial_d * 5.0);
    }

    #[test]
    fn pinned_node_stays_fixed_and_pause_freezes_motion() {
        let visible = make_visible(3, &[(0, 1), (1, 2)]);
        let mut sim = Simulation::from_visible(&visible, &HashMap::new(), Forces::default());
        sim.set_pin(VisibleIdx(0), Some((120.0, -80.0)));
        sim.prewarm(30);
        let pinned = sim.body(VisibleIdx(0));
        assert_eq!((pinned.x, pinned.y), (120.0, -80.0));

        sim.toggle_pause();
        assert!(!sim.step_once());
        sim.toggle_pause();
        sim.reheat(0.8);
        assert!(sim.step_once());
    }

    #[test]
    fn coincident_nodes_and_non_finite_prev_positions_stay_finite() {
        let visible = make_visible(4, &[(0, 1), (2, 3)]);
        let prev = HashMap::from([
            (NodeId(0), (0.0, 0.0)),
            (NodeId(1), (0.0, 0.0)),
            (NodeId(2), (f32::NAN, f32::INFINITY)),
        ]);
        let mut sim = Simulation::from_visible(&visible, &prev, Forces::default());
        sim.prewarm(100);
        for b in sim.bodies() {
            assert!(b.x.is_finite() && b.y.is_finite() && b.vx.is_finite() && b.vy.is_finite());
        }
        assert!(sim.bounds().is_some());
    }

    #[test]
    fn snapshot_positions_preserves_coordinates_across_rebuilds() {
        let visible = make_visible(3, &[(0, 1)]);
        let mut sim = Simulation::from_visible(&visible, &HashMap::new(), Forces::default());
        sim.prewarm(40);
        let snap = sim.snapshot_positions();

        let sim2 = Simulation::from_visible(&visible, &snap, Forces::default());
        assert_eq!(sim2.alpha, 0.5);
        for (i, &id) in sim2.node_ids().iter().enumerate() {
            let b = sim2.body(VisibleIdx(i));
            assert_eq!((b.x, b.y), snap[&id]);
        }
    }
}
