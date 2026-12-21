//! Graph filtering, local-neighborhood BFS, structured query matching, and ranked search.

use std::collections::hash_map::Entry;
use std::collections::{HashMap, VecDeque};

use crate::model::{
    Edge, EdgeKind, FilterConfig, GraphScope, Node, NodeId, NodeKind, VisibleEdge, VisibleGraph,
    VisibleIdx, WorkspaceGraph,
};

/// Builds a filtered dense [`VisibleGraph`] from a [`WorkspaceGraph`] according to `filter` and `scope`.
pub fn build_visible_graph(
    graph: &WorkspaceGraph,
    filter: &FilterConfig,
    scope: GraphScope,
) -> VisibleGraph {
    match scope {
        GraphScope::Global => build_global_graph(graph, filter),
        GraphScope::Local { center, depth } => build_local_graph(graph, filter, center, depth),
    }
}

/// Checks whether a node matches `query` (space-separated AND).
///
/// Supports case-insensitive operators `path:`, `tag:` (with or without `#`), `file:`, `alias:`,
/// and plain substring matching against title, stem, key, aliases, and tags.
pub fn node_matches_query(graph: &WorkspaceGraph, id: NodeId, query: &str) -> bool {
    let Some(node) = graph.nodes.get(id.0) else {
        return false;
    };
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return true;
    }

    trimmed
        .split_whitespace()
        .all(|term| node_matches_term(node, term))
}

/// Ranks visible nodes matching `query` by specificity:
/// 1. Exact title / alias match
/// 2. Title / alias prefix
/// 3. Title / alias substring
/// 4. Path / stem / tag / structured query match
/// 5. Case-insensitive fuzzy subsequence
pub fn search_visible_nodes(
    graph: &WorkspaceGraph,
    visible: &VisibleGraph,
    query: &str,
) -> Vec<VisibleIdx> {
    let q_trimmed = query.trim();
    if q_trimmed.is_empty() {
        return Vec::new();
    }
    let q = q_trimmed.to_lowercase();
    let q_tag = q.trim_start_matches('#');

    let mut ranked: Vec<(u8, usize, usize, String, String, VisibleIdx)> = Vec::new();

    for (raw_idx, &node_id) in visible.nodes.iter().enumerate() {
        let Some(node) = graph.nodes.get(node_id.0) else {
            continue;
        };
        let title_lower = node.title.to_lowercase();
        let key_lower = node.key.to_lowercase();
        let aliases_lower: Vec<String> = node.aliases.iter().map(|a| a.to_lowercase()).collect();

        let match_rank: Option<(u8, usize)> = if title_lower == q {
            Some((0, 0))
        } else if aliases_lower.iter().any(|a| a == &q) {
            Some((0, 1))
        } else if title_lower.starts_with(&q) {
            Some((1, 0))
        } else if aliases_lower.iter().any(|a| a.starts_with(&q)) {
            Some((1, 1))
        } else if let Some(pos) = title_lower.find(&q) {
            Some((2, pos))
        } else if let Some(pos) = aliases_lower.iter().filter_map(|a| a.find(&q)).min() {
            Some((2, 1_000 + pos))
        } else if key_lower.contains(&q)
            || (!q_tag.is_empty() && node.tags.iter().any(|t| t.to_lowercase().contains(q_tag)))
            || node_matches_query(graph, node_id, q_trimmed)
        {
            Some((3, 0))
        } else if let Some(score) = fuzzy_subsequence_score(&title_lower, &q) {
            Some((4, score))
        } else if let Some(score) = aliases_lower
            .iter()
            .filter_map(|a| fuzzy_subsequence_score(a, &q))
            .min()
        {
            Some((4, 5_000 + score))
        } else {
            fuzzy_subsequence_score(&key_lower, &q).map(|score| (4, 10_000 + score))
        };

        if let Some((tier, sub_score)) = match_rank {
            ranked.push((
                tier,
                sub_score,
                title_lower.len(),
                title_lower,
                key_lower,
                VisibleIdx(raw_idx),
            ));
        }
    }

    ranked.sort_by(|a, b| {
        a.0.cmp(&b.0)
            .then_with(|| a.1.cmp(&b.1))
            .then_with(|| a.2.cmp(&b.2))
            .then_with(|| a.3.cmp(&b.3))
            .then_with(|| a.4.cmp(&b.4))
            .then_with(|| a.5.cmp(&b.5))
    });

    ranked.into_iter().map(|entry| entry.5).collect()
}

fn kind_allowed(kind: NodeKind, filter: &FilterConfig) -> bool {
    match kind {
        NodeKind::Note => true,
        NodeKind::Tag => filter.show_tags,
        NodeKind::Attachment => filter.show_attachments,
        NodeKind::Unresolved => filter.show_unresolved,
        NodeKind::Folder => filter.show_folders,
    }
}

fn edge_kind_allowed(kind: EdgeKind, filter: &FilterConfig) -> bool {
    match kind {
        EdgeKind::Wikilink | EdgeKind::MarkdownLink => true,
        EdgeKind::Tag => filter.show_tags,
        EdgeKind::FolderHierarchy => filter.show_folders,
    }
}

fn node_matches_term(node: &Node, term: &str) -> bool {
    let lower = term.to_lowercase();

    if let Some(val) = lower.strip_prefix("path:") {
        if val.is_empty() {
            return true;
        }
        if node.kind == NodeKind::Tag {
            return false;
        }
        if let Some(ref rel) = node.rel_path {
            let rel_slash = rel.to_string_lossy().replace('\\', "/").to_lowercase();
            if rel_slash.contains(val) {
                return true;
            }
        }
        let key_path = node
            .key
            .strip_prefix("folder:")
            .unwrap_or(&node.key)
            .to_lowercase();
        return key_path.contains(val);
    }

    if let Some(val) = lower.strip_prefix("tag:") {
        let tag_val = val.trim_start_matches('#');
        if tag_val.is_empty() {
            return true;
        }
        if node.kind == NodeKind::Tag {
            let key_tag = node.key.trim_start_matches('#').to_lowercase();
            let title_tag = node.title.trim_start_matches('#').to_lowercase();
            return key_tag.contains(tag_val) || title_tag.contains(tag_val);
        }
        return node.tags.iter().any(|t| t.to_lowercase().contains(tag_val));
    }

    if let Some(val) = lower.strip_prefix("file:") {
        if val.is_empty() {
            return true;
        }
        if node.kind == NodeKind::Tag {
            return false;
        }
        if node.title.to_lowercase().contains(val) || node.stem.to_lowercase().contains(val) {
            return true;
        }
        if let Some(ref rel) = node.rel_path
            && let Some(fname) = rel.file_name()
            && fname.to_string_lossy().to_lowercase().contains(val)
        {
            return true;
        }
        let last_seg = node
            .key
            .rsplit('/')
            .next()
            .unwrap_or(&node.key)
            .to_lowercase();
        return last_seg.contains(val);
    }

    if let Some(val) = lower.strip_prefix("alias:") {
        if val.is_empty() {
            return true;
        }
        if node.kind == NodeKind::Tag {
            return false;
        }
        return node.aliases.iter().any(|a| a.to_lowercase().contains(val));
    }

    if node.title.to_lowercase().contains(&lower)
        || node.stem.to_lowercase().contains(&lower)
        || node.key.to_lowercase().contains(&lower)
        || node
            .aliases
            .iter()
            .any(|a| a.to_lowercase().contains(&lower))
    {
        return true;
    }

    let tag_needle = lower.strip_prefix('#').unwrap_or(&lower);
    !tag_needle.is_empty()
        && node
            .tags
            .iter()
            .any(|t| t.to_lowercase().contains(tag_needle))
}

fn build_global_graph(graph: &WorkspaceGraph, filter: &FilterConfig) -> VisibleGraph {
    let n = graph.nodes.len();
    let mut allowed = vec![false; n];
    for (idx, node) in graph.nodes.iter().enumerate() {
        if kind_allowed(node.kind, filter) && node_matches_query(graph, node.id, &filter.query) {
            allowed[idx] = true;
        }
    }

    let kept_edges: Vec<Edge> = graph
        .edges
        .iter()
        .copied()
        .filter(|e| {
            e.source != e.target
                && e.source.0 < n
                && e.target.0 < n
                && edge_kind_allowed(e.kind, filter)
                && allowed[e.source.0]
                && allowed[e.target.0]
        })
        .collect();

    if !filter.show_orphans {
        let mut raw_degree = vec![0usize; n];
        for e in &kept_edges {
            raw_degree[e.source.0] += 1;
            raw_degree[e.target.0] += 1;
        }
        for (idx, slot) in allowed.iter_mut().enumerate() {
            if *slot && raw_degree[idx] == 0 {
                *slot = false;
            }
        }
    }

    project_visible_graph(graph, &allowed, &kept_edges, None)
}

fn build_local_graph(
    graph: &WorkspaceGraph,
    filter: &FilterConfig,
    center: NodeId,
    depth: u8,
) -> VisibleGraph {
    let n = graph.nodes.len();
    if center.0 >= n {
        return VisibleGraph::default();
    }

    let max_depth = depth.clamp(1, 5);
    let mut eligible = vec![false; n];
    for (idx, node) in graph.nodes.iter().enumerate() {
        if node.id == center
            || (kind_allowed(node.kind, filter)
                && node_matches_query(graph, node.id, &filter.query))
        {
            eligible[idx] = true;
        }
    }

    let mut adj: Vec<Vec<NodeId>> = vec![Vec::new(); n];
    let mut candidate_edges = Vec::new();
    for &e in &graph.edges {
        if e.source == e.target || e.source.0 >= n || e.target.0 >= n {
            continue;
        }
        if !edge_kind_allowed(e.kind, filter) {
            continue;
        }
        if eligible[e.source.0] && eligible[e.target.0] {
            adj[e.source.0].push(e.target);
            adj[e.target.0].push(e.source);
            candidate_edges.push(e);
        }
    }

    let mut hops: HashMap<NodeId, u8> = HashMap::new();
    let mut queue: VecDeque<NodeId> = VecDeque::new();
    hops.insert(center, 0);
    queue.push_back(center);

    while let Some(u) = queue.pop_front() {
        let h = hops[&u];
        if h >= max_depth {
            continue;
        }
        for &v in &adj[u.0] {
            if let Entry::Vacant(entry) = hops.entry(v) {
                entry.insert(h + 1);
                queue.push_back(v);
            }
        }
    }

    let mut in_bfs = vec![false; n];
    for &id in hops.keys() {
        in_bfs[id.0] = true;
    }

    let kept_edges: Vec<Edge> = candidate_edges
        .into_iter()
        .filter(|e| in_bfs[e.source.0] && in_bfs[e.target.0])
        .collect();

    let step = 30.0 / max_depth as f32;
    let weights_by_id: HashMap<NodeId, f32> = hops
        .into_iter()
        .map(|(id, hop)| (id, 30.0 - step * hop as f32))
        .collect();

    project_visible_graph(graph, &in_bfs, &kept_edges, Some(&weights_by_id))
}

fn project_visible_graph(
    graph: &WorkspaceGraph,
    included: &[bool],
    edges: &[Edge],
    weights_by_id: Option<&HashMap<NodeId, f32>>,
) -> VisibleGraph {
    let mut nodes = Vec::new();
    let mut index_of = HashMap::new();
    let mut local_weights = weights_by_id.map(|_| Vec::new());

    for (idx, &keep) in included.iter().enumerate() {
        if !keep {
            continue;
        }
        let id = graph.nodes[idx].id;
        let vis_idx = VisibleIdx(nodes.len());
        nodes.push(id);
        index_of.insert(id, vis_idx);
        if let (Some(out_w), Some(map)) = (local_weights.as_mut(), weights_by_id) {
            out_w.push(map.get(&id).copied().unwrap_or(0.0));
        }
    }

    let mut degree = vec![0usize; nodes.len()];
    let mut visible_edges = Vec::with_capacity(edges.len());

    for e in edges {
        if let (Some(&src), Some(&dst)) = (index_of.get(&e.source), index_of.get(&e.target)) {
            if src == dst {
                continue;
            }
            visible_edges.push(VisibleEdge {
                source: src,
                target: dst,
                kind: e.kind,
            });
            degree[src.0] += 1;
            degree[dst.0] += 1;
        }
    }

    VisibleGraph {
        nodes,
        edges: visible_edges,
        degree,
        index_of,
        local_weights,
    }
}

fn fuzzy_subsequence_score(haystack: &str, needle: &str) -> Option<usize> {
    let mut needle_chars = needle.chars();
    let mut current = needle_chars.next()?;

    let mut first_pos: Option<usize> = None;
    let mut prev_pos: Option<usize> = None;
    let mut gaps = 0usize;

    for (pos, ch) in haystack.chars().enumerate() {
        if ch == current {
            if first_pos.is_none() {
                first_pos = Some(pos);
            }
            if let Some(prev) = prev_pos {
                gaps += pos - prev - 1;
            }
            prev_pos = Some(pos);
            match needle_chars.next() {
                Some(next) => current = next,
                None => return Some(first_pos.unwrap_or(0) + gaps * 2),
            }
        }
    }

    None
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;

    fn make_graph() -> WorkspaceGraph {
        let mut g = WorkspaceGraph::default();
        let mut push = |key: &str,
                        title: &str,
                        stem: &str,
                        kind: NodeKind,
                        rel: Option<&str>,
                        aliases: &[&str],
                        tags: &[&str]| {
            let id = NodeId(g.nodes.len());
            g.by_key.insert(key.to_string(), id);
            g.nodes.push(Node {
                id,
                key: key.to_string(),
                title: title.to_string(),
                stem: stem.to_string(),
                kind,
                rel_path: rel.map(PathBuf::from),
                abs_path: None,
                top_folder: None,
                aliases: aliases.iter().map(|s| s.to_string()).collect(),
                tags: tags.iter().map(|s| s.to_string()).collect(),
                headings: Vec::new(),
            });
            id
        };

        let root_f = push("folder:.", "ws", "ws", NodeKind::Folder, Some("."), &[], &[]);
        let proj_f = push(
            "folder:projects",
            "projects",
            "projects",
            NodeKind::Folder,
            Some("projects"),
            &[],
            &[],
        );
        let a = push(
            "projects/alpha.md",
            "Alpha",
            "alpha",
            NodeKind::Note,
            Some("projects/alpha.md"),
            &["First Project"],
            &["rust", "tui"],
        );
        let b = push(
            "projects/beta.md",
            "Beta",
            "beta",
            NodeKind::Note,
            Some("projects/beta.md"),
            &["Second"],
            &["rust"],
        );
        let c = push(
            "notes/gamma.md",
            "Gamma",
            "gamma",
            NodeKind::Note,
            Some("notes/gamma.md"),
            &[],
            &["ideas"],
        );
        let orphan = push(
            "notes/orphan.md",
            "Orphan",
            "orphan",
            NodeKind::Note,
            Some("notes/orphan.md"),
            &[],
            &[],
        );
        let pic = push(
            "assets/diagram.png",
            "diagram.png",
            "diagram",
            NodeKind::Attachment,
            Some("assets/diagram.png"),
            &[],
            &[],
        );
        let ghost = push(
            "unresolved:future",
            "Future",
            "Future",
            NodeKind::Unresolved,
            None,
            &[],
            &[],
        );
        let tag_rust = push("#rust", "#rust", "rust", NodeKind::Tag, None, &[], &[]);

        g.edges.extend([
            Edge {
                source: root_f,
                target: proj_f,
                kind: EdgeKind::FolderHierarchy,
                line: None,
            },
            Edge {
                source: proj_f,
                target: a,
                kind: EdgeKind::FolderHierarchy,
                line: None,
            },
            Edge {
                source: a,
                target: b,
                kind: EdgeKind::Wikilink,
                line: Some(1),
            },
            Edge {
                source: b,
                target: c,
                kind: EdgeKind::Wikilink,
                line: Some(2),
            },
            Edge {
                source: c,
                target: ghost,
                kind: EdgeKind::Wikilink,
                line: Some(3),
            },
            Edge {
                source: a,
                target: pic,
                kind: EdgeKind::MarkdownLink,
                line: Some(4),
            },
            Edge {
                source: a,
                target: tag_rust,
                kind: EdgeKind::Tag,
                line: None,
            },
        ]);

        let _ = orphan;
        g
    }

    #[test]
    fn global_filter_respects_toggles_and_orphans() {
        let g = make_graph();
        let vis = build_visible_graph(&g, &FilterConfig::default(), GraphScope::Global);
        assert!(vis.visible_index(g.by_key["projects/alpha.md"]).is_some());
        assert!(vis.visible_index(g.by_key["notes/orphan.md"]).is_some());
        assert!(vis.visible_index(g.by_key["unresolved:future"]).is_some());
        assert!(vis.visible_index(g.by_key["#rust"]).is_none());
        assert!(vis.visible_index(g.by_key["assets/diagram.png"]).is_none());
        assert!(vis.visible_index(g.by_key["folder:projects"]).is_none());

        let no_orphans = FilterConfig {
            show_orphans: false,
            show_tags: true,
            show_attachments: true,
            show_folders: true,
            show_unresolved: false,
            ..FilterConfig::default()
        };
        let vis2 = build_visible_graph(&g, &no_orphans, GraphScope::Global);
        assert!(vis2.visible_index(g.by_key["notes/orphan.md"]).is_none());
        assert!(vis2.visible_index(g.by_key["unresolved:future"]).is_none());
        assert!(vis2.visible_index(g.by_key["#rust"]).is_some());
        assert!(vis2.visible_index(g.by_key["assets/diagram.png"]).is_some());
        assert!(vis2.visible_index(g.by_key["folder:projects"]).is_some());
    }

    #[test]
    fn query_supports_path_tag_file_alias_and_plain_and_terms() {
        let g = make_graph();
        let alpha = g.by_key["projects/alpha.md"];
        let beta = g.by_key["projects/beta.md"];
        let tag_rust = g.by_key["#rust"];

        assert!(node_matches_query(&g, alpha, ""));
        assert!(node_matches_query(
            &g,
            alpha,
            "path:projects tag:#RUST file:alpha alias:first"
        ));
        assert!(!node_matches_query(&g, beta, "alias:first"));
        assert!(node_matches_query(&g, alpha, "project"));
        assert!(node_matches_query(&g, tag_rust, "tag:rust"));
        assert!(!node_matches_query(&g, tag_rust, "alias:rust"));
    }

    #[test]
    fn local_bfs_clamps_depth_computes_weights_and_keeps_center() {
        let g = make_graph();
        let alpha = g.by_key["projects/alpha.md"];
        let beta = g.by_key["projects/beta.md"];
        let ghost = g.by_key["unresolved:future"];
        let orphan = g.by_key["notes/orphan.md"];

        let vis1 = build_visible_graph(
            &g,
            &FilterConfig::default(),
            GraphScope::Local {
                center: beta,
                depth: 1,
            },
        );
        assert_eq!(vis1.len(), 3);
        assert!(vis1.visible_index(ghost).is_none());
        let w1 = vis1.local_weights.as_ref().unwrap();
        assert_eq!(w1[vis1.visible_index(beta).unwrap().0], 30.0);
        assert_eq!(w1[vis1.visible_index(alpha).unwrap().0], 0.0);

        let vis2 = build_visible_graph(
            &g,
            &FilterConfig::default(),
            GraphScope::Local {
                center: beta,
                depth: 2,
            },
        );
        assert!(vis2.visible_index(ghost).is_some());
        let w2 = vis2.local_weights.as_ref().unwrap();
        assert_eq!(w2[vis2.visible_index(beta).unwrap().0], 30.0);
        assert_eq!(w2[vis2.visible_index(alpha).unwrap().0], 15.0);
        assert_eq!(w2[vis2.visible_index(ghost).unwrap().0], 0.0);

        let strict = FilterConfig {
            show_orphans: false,
            query: "nomatch".to_string(),
            ..FilterConfig::default()
        };
        let vis_orphan = build_visible_graph(
            &g,
            &strict,
            GraphScope::Local {
                center: orphan,
                depth: 0,
            },
        );
        assert_eq!(vis_orphan.nodes, vec![orphan]);
        assert_eq!(vis_orphan.local_weights.as_ref().unwrap(), &[30.0]);
    }

    #[test]
    fn search_ranks_exact_title_and_alias_above_prefix_substring_path_and_fuzzy() {
        let mut g = WorkspaceGraph::default();
        let mut add = |key: &str, title: &str, aliases: &[&str]| {
            let id = NodeId(g.nodes.len());
            g.by_key.insert(key.to_string(), id);
            g.nodes.push(Node {
                id,
                key: key.to_string(),
                title: title.to_string(),
                stem: title.to_lowercase(),
                kind: NodeKind::Note,
                rel_path: Some(PathBuf::from(key)),
                abs_path: None,
                top_folder: None,
                aliases: aliases.iter().map(|s| s.to_string()).collect(),
                tags: Vec::new(),
                headings: Vec::new(),
            });
            id
        };

        let fuzzy = add("notes/fuzzy.md", "A Really Great System", &[]);
        let path_match = add("args/overview.md", "Overview", &[]);
        let substr = add("notes/sub.md", "my-args-doc", &[]);
        let prefix = add("notes/pre.md", "args-guide", &[]);
        let exact_alias = add("notes/aliased.md", "Command Line", &["args"]);
        let exact_title = add("notes/exact.md", "args", &[]);
        let nope = add("notes/nope.md", "zzzz", &[]);

        let vis = build_visible_graph(&g, &FilterConfig::default(), GraphScope::Global);
        let hits: Vec<NodeId> = search_visible_nodes(&g, &vis, "args")
            .into_iter()
            .map(|vi| vis.nodes[vi.0])
            .collect();

        assert_eq!(
            hits,
            vec![exact_title, exact_alias, prefix, substr, path_match, fuzzy]
        );
        assert!(!hits.contains(&nope));
        assert!(search_visible_nodes(&g, &vis, "   ").is_empty());
    }
}
