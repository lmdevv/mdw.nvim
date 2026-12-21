use std::collections::HashMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct NodeId(pub usize);

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct VisibleIdx(pub usize);

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum NodeKind {
    Note,
    Folder,
    Attachment,
    Unresolved,
    Tag,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum EdgeKind {
    Wikilink,
    MarkdownLink,
    Tag,
    FolderHierarchy,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Heading {
    pub level: u8,
    pub text: String,
    pub line: usize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Node {
    pub id: NodeId,
    pub key: String,
    pub title: String,
    pub stem: String,
    pub kind: NodeKind,
    pub rel_path: Option<PathBuf>,
    pub abs_path: Option<PathBuf>,
    pub top_folder: Option<String>,
    pub aliases: Vec<String>,
    pub tags: Vec<String>,
    pub headings: Vec<Heading>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Edge {
    pub source: NodeId,
    pub target: NodeId,
    pub kind: EdgeKind,
    pub line: Option<usize>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ColorGroup {
    pub query: String,
    pub rgb: (u8, u8, u8),
}

#[derive(Clone, Debug, Default)]
pub struct WorkspaceGraph {
    pub root: PathBuf,
    pub nodes: Vec<Node>,
    pub edges: Vec<Edge>,
    pub by_key: HashMap<String, NodeId>,
    pub folder_names: Vec<String>,
    pub color_groups: Vec<ColorGroup>,
}

impl WorkspaceGraph {
    pub fn node(&self, id: NodeId) -> &Node {
        &self.nodes[id.0]
    }

    pub fn out_neighbors(&self, id: NodeId) -> Vec<(NodeId, EdgeKind, Option<usize>)> {
        self.edges
            .iter()
            .filter(|e| e.source == id)
            .map(|e| (e.target, e.kind, e.line))
            .collect()
    }

    pub fn in_neighbors(&self, id: NodeId) -> Vec<(NodeId, EdgeKind, Option<usize>)> {
        self.edges
            .iter()
            .filter(|e| e.target == id)
            .map(|e| (e.source, e.kind, e.line))
            .collect()
    }

    /// Resolves a note path (absolute or relative), key, stem, title, or alias to a [`NodeId`].
    pub fn resolve_query(&self, query: &str) -> Option<NodeId> {
        let trimmed = query.trim();
        if trimmed.is_empty() {
            return None;
        }

        let query_path = Path::new(trimmed);
        if query_path.is_absolute() {
            if let Ok(canon) = std::fs::canonicalize(query_path)
                && let Some(node) = self
                    .nodes
                    .iter()
                    .find(|n| n.abs_path.as_deref() == Some(canon.as_path()))
            {
                return Some(node.id);
            }
            if let Some(node) = self
                .nodes
                .iter()
                .find(|n| n.abs_path.as_deref() == Some(query_path))
            {
                return Some(node.id);
            }
        }

        let normalized = trimmed.replace('\\', "/");
        if let Some(&id) = self.by_key.get(&normalized) {
            return Some(id);
        }

        let q = normalized.to_lowercase();
        let mut best: Option<(u8, u8, usize, NodeId)> = None;
        for node in &self.nodes {
            let key_l = node.key.to_lowercase();
            let title_l = node.title.to_lowercase();
            let stem_l = node.stem.to_lowercase();
            let rel_l = node
                .rel_path
                .as_ref()
                .map(|p| p.to_string_lossy().replace('\\', "/").to_lowercase());

            let tier = if rel_l.as_deref() == Some(q.as_str())
                || key_l == q
                || title_l == q
                || stem_l == q
                || node.aliases.iter().any(|a| a.to_lowercase() == q)
            {
                Some(0u8)
            } else if title_l.starts_with(&q) || stem_l.starts_with(&q) || key_l.starts_with(&q) {
                Some(1u8)
            } else if title_l.contains(&q)
                || key_l.contains(&q)
                || node.aliases.iter().any(|a| a.to_lowercase().contains(&q))
            {
                Some(2u8)
            } else {
                None
            };

            if let Some(tier) = tier {
                let kind_rank = if node.kind == NodeKind::Note { 0u8 } else { 1u8 };
                let cand = (tier, kind_rank, node.key.len(), node.id);
                if best.is_none_or(|b| cand < b) {
                    best = Some(cand);
                }
            }
        }

        best.map(|(_, _, _, id)| id)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GraphScope {
    Global,
    Local { center: NodeId, depth: u8 },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FilterConfig {
    pub show_orphans: bool,
    pub show_tags: bool,
    pub show_unresolved: bool,
    pub show_attachments: bool,
    pub show_folders: bool,
    pub show_arrows: bool,
    pub color_by_folder: bool,
    pub query: String,
}

impl Default for FilterConfig {
    fn default() -> Self {
        Self {
            show_orphans: true,
            show_tags: false,
            show_unresolved: true,
            show_attachments: false,
            show_folders: false,
            show_arrows: false,
            color_by_folder: true,
            query: String::new(),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VisibleEdge {
    pub source: VisibleIdx,
    pub target: VisibleIdx,
    pub kind: EdgeKind,
}

#[derive(Clone, Debug, Default)]
pub struct VisibleGraph {
    pub nodes: Vec<NodeId>,
    pub edges: Vec<VisibleEdge>,
    pub degree: Vec<usize>,
    pub index_of: HashMap<NodeId, VisibleIdx>,
    pub local_weights: Option<Vec<f32>>,
}

impl VisibleGraph {
    pub fn len(&self) -> usize {
        self.nodes.len()
    }

    pub fn is_empty(&self) -> bool {
        self.nodes.is_empty()
    }

    pub fn visible_index(&self, id: NodeId) -> Option<VisibleIdx> {
        self.index_of.get(&id).copied()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum OpenMode {
    Edit,
    Vsplit,
    Split,
    Tab,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum OpenTarget {
    Note {
        path: PathBuf,
        line: Option<usize>,
    },
    Unresolved {
        key: String,
        title: String,
        source: Option<String>,
    },
}
