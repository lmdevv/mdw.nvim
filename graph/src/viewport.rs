//! Aspect-corrected 2D viewport, coordinate transforms, hit-testing, and spatial navigation.

use crate::model::VisibleIdx;
use crate::sim::Body;

/// Minimum allowed horizontal terminal cells per world unit (zoomed out).
pub const MIN_SCALE: f32 = 0.001;
/// Maximum allowed horizontal terminal cells per world unit (zoomed in).
pub const MAX_SCALE: f32 = 4.0;

/// Cardinal direction for keyboard-based spatial node navigation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NavDir {
    Up,
    Down,
    Left,
    Right,
}

/// 2D world-to-terminal camera with aspect correction for tall character cells.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Viewport {
    pub center_x: f32,
    pub center_y: f32,
    pub scale: f32,
    pub cell_aspect: f32,
}

impl Default for Viewport {
    fn default() -> Self {
        Self {
            center_x: 0.0,
            center_y: 0.0,
            scale: 0.05,
            cell_aspect: 2.0,
        }
    }
}

impl Viewport {
    /// Converts a world coordinate `(wx, wy)` to fractional terminal cell coordinates `(cx, cy)`.
    pub fn world_to_cell(&self, wx: f32, wy: f32, width: u16, height: u16) -> (f32, f32) {
        let cx = width as f32 * 0.5 + (wx - self.center_x) * self.scale;
        let cy = height as f32 * 0.5 + (wy - self.center_y) * (self.scale / self.cell_aspect);
        (cx, cy)
    }

    /// Exact inverse of [`Self::world_to_cell`].
    pub fn cell_to_world(&self, cx: f32, cy: f32, width: u16, height: u16) -> (f32, f32) {
        let wx = self.center_x + (cx - width as f32 * 0.5) / self.scale;
        let wy = self.center_y + (cy - height as f32 * 0.5) * self.cell_aspect / self.scale;
        (wx, wy)
    }

    /// Converts a world coordinate to Braille subpixel coordinates (2x4 subpixels per cell).
    pub fn world_to_subpixel(&self, wx: f32, wy: f32, width: u16, height: u16) -> (f32, f32) {
        let (cx, cy) = self.world_to_cell(wx, wy, width, height);
        (cx * 2.0, cy * 4.0)
    }

    /// Pans the camera so rendered content shifts on screen by `(dcx, dcy)` terminal cells.
    pub fn pan_cells(&mut self, dcx: f32, dcy: f32) {
        self.center_x -= dcx / self.scale;
        self.center_y -= dcy * self.cell_aspect / self.scale;
    }

    /// Multiplies `scale` by `factor` (clamped to `[MIN_SCALE, MAX_SCALE]`), optionally keeping
    /// the world point under `anchor_cell` fixed on screen.
    pub fn zoom_by(
        &mut self,
        factor: f32,
        anchor_cell: Option<(f32, f32)>,
        width: u16,
        height: u16,
    ) {
        if !factor.is_finite() || factor <= 0.0 {
            return;
        }
        let new_scale = (self.scale * factor).clamp(MIN_SCALE, MAX_SCALE);
        if let Some((acx, acy)) = anchor_cell {
            let (wx, wy) = self.cell_to_world(acx, acy, width, height);
            self.scale = new_scale;
            self.center_x = wx - (acx - width as f32 * 0.5) / self.scale;
            self.center_y = wy - (acy - height as f32 * 0.5) * self.cell_aspect / self.scale;
        } else {
            self.scale = new_scale;
        }
    }

    /// Centers the camera on the bounding box midpoint and picks the largest clamped scale
    /// that fits the box inside `(width, height)` scaled by `padding_ratio`.
    #[allow(clippy::too_many_arguments)]
    pub fn fit_bounds(
        &mut self,
        min_x: f32,
        min_y: f32,
        max_x: f32,
        max_y: f32,
        width: u16,
        height: u16,
        padding_ratio: f32,
    ) {
        let (min_x, max_x) = if min_x <= max_x {
            (min_x, max_x)
        } else {
            (max_x, min_x)
        };
        let (min_y, max_y) = if min_y <= max_y {
            (min_y, max_y)
        } else {
            (max_y, min_y)
        };

        self.center_x = (min_x + max_x) * 0.5;
        self.center_y = (min_y + max_y) * 0.5;

        if width == 0 || height == 0 {
            self.scale = self.scale.clamp(MIN_SCALE, MAX_SCALE);
            return;
        }

        let pad = padding_ratio.clamp(0.05, 1.0);
        let span_x = max_x - min_x;
        let span_y = max_y - min_y;

        const EPS: f32 = 1e-4;
        let target_scale = match (span_x > EPS, span_y > EPS) {
            (true, true) => {
                let sx = (width as f32 * pad) / span_x;
                let sy = (height as f32 * pad * self.cell_aspect) / span_y;
                sx.min(sy)
            }
            (true, false) => (width as f32 * pad) / span_x,
            (false, true) => (height as f32 * pad * self.cell_aspect) / span_y,
            (false, false) => Self::default().scale,
        };

        self.scale = target_scale.clamp(MIN_SCALE, MAX_SCALE);
    }

    /// Finds the nearest body in aspect-corrected visual distance within `max_cell_dist`.
    pub fn hit_test_node(
        &self,
        bodies: &[Body],
        cell_x: f32,
        cell_y: f32,
        width: u16,
        height: u16,
        max_cell_dist: f32,
    ) -> Option<VisibleIdx> {
        if !max_cell_dist.is_finite() || max_cell_dist < 0.0 {
            return None;
        }
        let max_d2 = max_cell_dist * max_cell_dist;
        let mut best: Option<(usize, f32)> = None;

        for (i, body) in bodies.iter().enumerate() {
            let (nx, ny) = self.world_to_cell(body.x, body.y, width, height);
            let dx = nx - cell_x;
            let dy = (ny - cell_y) * self.cell_aspect;
            let d2 = dx * dx + dy * dy;
            if d2 <= max_d2 && best.is_none_or(|(_, best_d2)| d2 < best_d2) {
                best = Some((i, d2));
            }
        }

        best.map(|(i, _)| VisibleIdx(i))
    }

    /// Finds the best spatial neighbor of `from` in world space within a directional cone.
    pub fn spatial_neighbor(
        &self,
        bodies: &[Body],
        from: VisibleIdx,
        dir: NavDir,
    ) -> Option<VisibleIdx> {
        let origin = *bodies.get(from.0)?;
        let mut best: Option<(usize, f32)> = None;

        for (i, body) in bodies.iter().enumerate() {
            if i == from.0 {
                continue;
            }
            let dx = body.x - origin.x;
            let dy = body.y - origin.y;
            let (primary, perp) = match dir {
                NavDir::Right => (dx, dy.abs()),
                NavDir::Left => (-dx, dy.abs()),
                NavDir::Down => (dy, dx.abs()),
                NavDir::Up => (-dy, dx.abs()),
            };

            if primary <= 1e-4 || perp > primary * 2.0 {
                continue;
            }

            let score = primary + 2.0 * perp;
            if best.is_none_or(|(_, best_score)| score < best_score) {
                best = Some((i, score));
            }
        }

        best.map(|(i, _)| VisibleIdx(i))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn body_at(x: f32, y: f32) -> Body {
        Body {
            x,
            y,
            ..Body::default()
        }
    }

    #[test]
    fn world_cell_roundtrip_subpixel_and_pan() {
        let mut vp = Viewport {
            center_x: 123.5,
            center_y: -45.25,
            scale: 0.125,
            cell_aspect: 2.0,
        };
        let (w, h) = (120, 40);
        for &(wx, wy) in &[(0.0, 0.0), (123.5, -45.25), (-400.0, 310.75)] {
            let (cx, cy) = vp.world_to_cell(wx, wy, w, h);
            let (rx, ry) = vp.cell_to_world(cx, cy, w, h);
            assert!((rx - wx).abs() < 1e-3 && (ry - wy).abs() < 1e-3);

            let (sx, sy) = vp.world_to_subpixel(wx, wy, w, h);
            assert!((sx - cx * 2.0).abs() < 1e-4 && (sy - cy * 4.0).abs() < 1e-4);
        }

        let (cx0, cy0) = vp.world_to_cell(50.0, -30.0, w, h);
        vp.pan_cells(12.0, -5.0);
        let (cx1, cy1) = vp.world_to_cell(50.0, -30.0, w, h);
        assert!((cx1 - (cx0 + 12.0)).abs() < 1e-3 && (cy1 - (cy0 - 5.0)).abs() < 1e-3);
    }

    #[test]
    fn zoom_by_preserves_anchor_world_point() {
        let mut vp = Viewport {
            center_x: 40.0,
            center_y: -20.0,
            scale: 0.08,
            cell_aspect: 2.0,
        };
        let (w, h) = (160, 50);
        let anchor = (37.5, 19.25);
        let (wx, wy) = vp.cell_to_world(anchor.0, anchor.1, w, h);

        vp.zoom_by(1.75, Some(anchor), w, h);
        let (cx, cy) = vp.world_to_cell(wx, wy, w, h);
        assert!((cx - anchor.0).abs() < 1e-3 && (cy - anchor.1).abs() < 1e-3);

        vp.zoom_by(1000.0, Some(anchor), w, h);
        assert_eq!(vp.scale, MAX_SCALE);
        let (cx2, cy2) = vp.world_to_cell(wx, wy, w, h);
        assert!((cx2 - anchor.0).abs() < 1e-3 && (cy2 - anchor.1).abs() < 1e-3);
    }

    #[test]
    fn fit_bounds_keeps_corners_inside_and_handles_degenerate_box() {
        let mut vp = Viewport::default();
        let (w, h) = (120, 40);
        let (min_x, min_y, max_x, max_y) = (-300.0, -500.0, 700.0, 200.0);
        vp.fit_bounds(min_x, min_y, max_x, max_y, w, h, 0.85);

        assert!((vp.center_x - 200.0).abs() < 1e-3);
        assert!((vp.center_y - (-150.0)).abs() < 1e-3);
        for &(wx, wy) in &[
            (min_x, min_y),
            (min_x, max_y),
            (max_x, min_y),
            (max_x, max_y),
        ] {
            let (cx, cy) = vp.world_to_cell(wx, wy, w, h);
            assert!(cx >= 0.0 && cx <= w as f32 && cy >= 0.0 && cy <= h as f32);
        }

        vp.fit_bounds(42.0, -13.0, 42.0, -13.0, w, h, 0.85);
        assert_eq!((vp.center_x, vp.center_y), (42.0, -13.0));
        assert!(vp.scale.is_finite() && (MIN_SCALE..=MAX_SCALE).contains(&vp.scale));
    }

    #[test]
    fn hit_test_node_and_spatial_neighbors() {
        let vp = Viewport {
            center_x: 0.0,
            center_y: 0.0,
            scale: 1.0,
            cell_aspect: 2.0,
        };
        let (w, h) = (100, 40);
        let bodies = [
            body_at(0.0, 0.0),
            body_at(3.0, 0.0),
            body_at(0.0, 4.0),
            body_at(-5.0, 0.0),
            body_at(0.0, -4.0),
        ];

        assert_eq!(
            vp.hit_test_node(&bodies, 50.4, 20.1, w, h, 2.0),
            Some(VisibleIdx(0))
        );
        assert_eq!(
            vp.hit_test_node(&bodies, 50.0, 21.5, w, h, 2.0),
            Some(VisibleIdx(2))
        );
        assert_eq!(vp.hit_test_node(&bodies, 10.0, 5.0, w, h, 2.0), None);

        assert_eq!(
            vp.spatial_neighbor(&bodies, VisibleIdx(0), NavDir::Right),
            Some(VisibleIdx(1))
        );
        assert_eq!(
            vp.spatial_neighbor(&bodies, VisibleIdx(0), NavDir::Down),
            Some(VisibleIdx(2))
        );
        assert_eq!(
            vp.spatial_neighbor(&bodies, VisibleIdx(0), NavDir::Left),
            Some(VisibleIdx(3))
        );
        assert_eq!(
            vp.spatial_neighbor(&bodies, VisibleIdx(0), NavDir::Up),
            Some(VisibleIdx(4))
        );
        assert_eq!(
            vp.spatial_neighbor(&bodies, VisibleIdx(1), NavDir::Right),
            None
        );
    }
}
