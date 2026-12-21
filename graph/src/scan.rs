//! Workspace scanner, Markdown link resolver, and `.obsidian/graph.json` loader.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read};
use std::path::{Component, Path, PathBuf};

use anyhow::{Context, Result, bail};
use serde_json::Value;
use walkdir::WalkDir;

use crate::markdown::{LinkSyntax, ParsedLink, parse_markdown};
use crate::model::{ColorGroup, Edge, EdgeKind, Node, NodeId, NodeKind, WorkspaceGraph};

const PREVIEW_MAX_BYTES: u64 = 256 * 1024;
const DEFAULT_EXTENSIONS: &[&str] = &["md", "markdown", "mdc", "mdx", "mkd"];

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ObsidianGraphDefaults {
    pub show_tags: Option<bool>,
    pub show_attachments: Option<bool>,
    pub hide_unresolved: Option<bool>,
    pub show_orphans: Option<bool>,
    pub show_arrow: Option<bool>,
    pub search: Option<String>,
    pub color_groups: Vec<ColorGroup>,
    pub center_strength: Option<f32>,
    pub repel_strength: Option<f32>,
    pub link_strength: Option<f32>,
    pub link_distance: Option<f32>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScanOptions {
    pub extensions: Vec<String>,
}

impl Default for ScanOptions {
    fn default() -> Self {
        Self {
            extensions: DEFAULT_EXTENSIONS.iter().map(|s| (*s).to_string()).collect(),
        }
    }
}

#[derive(Clone, Debug)]
pub struct ScanResult {
    pub graph: WorkspaceGraph,
    pub obsidian_defaults: Option<ObsidianGraphDefaults>,
}

/// Reads up to `max_lines` from a note file safely, replacing invalid UTF-8 lossily.
pub fn read_note_preview(path: &Path, max_lines: usize) -> Result<String> {
    let file = File::open(path)
        .with_context(|| format!("failed to open file for preview: {}", path.display()))?;
    if max_lines == 0 {
        return Ok(String::new());
    }

    let mut reader = BufReader::new(file.take(PREVIEW_MAX_BYTES));
    let mut lines = Vec::with_capacity(max_lines.min(128));
    let mut buf = Vec::new();

    for _ in 0..max_lines {
        buf.clear();
        let read = reader
            .read_until(b'\n', &mut buf)
            .with_context(|| format!("failed to read preview from {}", path.display()))?;
        if read == 0 {
            break;
        }
        if buf.ends_with(b"\n") {
            buf.pop();
            if buf.ends_with(b"\r") {
                buf.pop();
            }
        }
        lines.push(String::from_utf8_lossy(&buf).into_owned());
    }

    Ok(lines.join("\n"))
}

/// Scans a Markdown workspace into a [`WorkspaceGraph`] and optional `.obsidian/graph.json` defaults.
pub fn scan_workspace(root: &Path, opts: &ScanOptions) -> Result<ScanResult> {
    if !root.exists() {
        bail!("path does not exist: {}", root.display());
    }
    if !root.is_dir() {
        bail!("path is not a directory: {}", root.display());
    }

    let root = fs::canonicalize(root)
        .with_context(|| format!("failed to canonicalize directory: {}", root.display()))?;
    let extensions = normalize_extensions(&opts.extensions);

    let mut graph = WorkspaceGraph {
        root: root.clone(),
        ..WorkspaceGraph::default()
    };

    let mut edge_set: HashSet<(NodeId, NodeId, EdgeKind)> = HashSet::new();
    let mut folder_name_set: HashSet<String> = HashSet::new();

    let root_title = root
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(".")
        .to_string();
    let root_id = push_node(
        &mut graph,
        Node {
            id: NodeId(0),
            key: "folder:.".to_string(),
            title: root_title.clone(),
            stem: root_title,
            kind: NodeKind::Folder,
            rel_path: Some(PathBuf::from(".")),
            abs_path: Some(root.clone()),
            top_folder: None,
            aliases: Vec::new(),
            tags: Vec::new(),
            headings: Vec::new(),
        },
    );

    let mut note_ids: Vec<NodeId> = Vec::new();
    let mut file_node_ids: Vec<NodeId> = Vec::new();
    let mut visited_dirs = HashSet::from([root.clone()]);

    let walker = WalkDir::new(&root)
        .follow_links(true)
        .sort_by_file_name()
        .into_iter();

    for entry_res in walker.filter_entry(|e| {
        if e.depth() == 0 {
            return true;
        }
        let name = e.file_name().to_string_lossy();
        if name.starts_with('.') || name == "node_modules" || name == "target" {
            return false;
        }
        !e.file_type().is_dir()
            || fs::canonicalize(e.path()).is_ok_and(|dir| visited_dirs.insert(dir))
    }) {
        let Ok(entry) = entry_res else {
            continue;
        };
        if entry.depth() == 0 {
            continue;
        }

        let abs_path = entry.path().to_path_buf();
        let Ok(rel_path) = abs_path.strip_prefix(&root) else {
            continue;
        };
        let rel_str = path_to_slash_string(rel_path);
        if rel_str.is_empty() {
            continue;
        }

        let parent_key = match rel_path.parent() {
            Some(p) if !p.as_os_str().is_empty() => format!("folder:{}", path_to_slash_string(p)),
            _ => "folder:.".to_string(),
        };
        let parent_id = graph.by_key.get(&parent_key).copied().unwrap_or(root_id);

        if entry.file_type().is_dir() {
            let title = entry.file_name().to_string_lossy().into_owned();
            let top_folder = first_component_string(rel_path);
            if let Some(ref tf) = top_folder {
                folder_name_set.insert(tf.clone());
            }
            let node_id = push_node(
                &mut graph,
                Node {
                    id: NodeId(0),
                    key: format!("folder:{rel_str}"),
                    title: title.clone(),
                    stem: title,
                    kind: NodeKind::Folder,
                    rel_path: Some(rel_path.to_path_buf()),
                    abs_path: Some(abs_path),
                    top_folder,
                    aliases: Vec::new(),
                    tags: Vec::new(),
                    headings: Vec::new(),
                },
            );
            add_edge(
                &mut graph,
                &mut edge_set,
                parent_id,
                node_id,
                EdgeKind::FolderHierarchy,
                None,
            );
        } else if entry.file_type().is_file() {
            let file_name = entry.file_name().to_string_lossy().into_owned();
            let top_folder = top_folder_for_file(rel_path);
            if let Some(ref tf) = top_folder {
                folder_name_set.insert(tf.clone());
            }

            let (kind, stem, title) = if let Some(stem) = strip_note_extension(&file_name, &extensions) {
                (NodeKind::Note, stem.clone(), stem)
            } else {
                let stem = abs_path
                    .file_stem()
                    .map(|s| s.to_string_lossy().into_owned())
                    .unwrap_or_else(|| file_name.clone());
                (NodeKind::Attachment, stem, file_name)
            };

            let node_id = push_node(
                &mut graph,
                Node {
                    id: NodeId(0),
                    key: rel_str,
                    title,
                    stem,
                    kind,
                    rel_path: Some(rel_path.to_path_buf()),
                    abs_path: Some(abs_path),
                    top_folder,
                    aliases: Vec::new(),
                    tags: Vec::new(),
                    headings: Vec::new(),
                },
            );
            add_edge(
                &mut graph,
                &mut edge_set,
                parent_id,
                node_id,
                EdgeKind::FolderHierarchy,
                None,
            );

            file_node_ids.push(node_id);
            if kind == NodeKind::Note {
                note_ids.push(node_id);
            }
        }
    }

    // Pass 1: Parse all Markdown notes so titles, aliases, tags, and headings are populated
    // before resolving alias-aware wikilinks.
    let mut parsed_links: Vec<(NodeId, Vec<ParsedLink>)> = Vec::with_capacity(note_ids.len());
    let mut tag_ids: HashMap<String, NodeId> = HashMap::new();

    for &note_id in &note_ids {
        let Some(abs_path) = graph.node(note_id).abs_path.clone() else {
            continue;
        };
        let Ok(bytes) = fs::read(&abs_path) else {
            continue;
        };
        if bytes.contains(&0) {
            continue;
        }
        let content = String::from_utf8_lossy(&bytes);
        let stem = graph.node(note_id).stem.clone();
        let parsed = parse_markdown(&content, &stem);

        for raw_tag in &parsed.tags {
            let lower = raw_tag.to_lowercase();
            if lower.is_empty() {
                continue;
            }
            let tag_node_id = *tag_ids.entry(lower.clone()).or_insert_with(|| {
                push_node(
                    &mut graph,
                    Node {
                        id: NodeId(0),
                        key: format!("#{lower}"),
                        title: format!("#{raw_tag}"),
                        stem: lower,
                        kind: NodeKind::Tag,
                        rel_path: None,
                        abs_path: None,
                        top_folder: None,
                        aliases: Vec::new(),
                        tags: Vec::new(),
                        headings: Vec::new(),
                    },
                )
            });
            add_edge(
                &mut graph,
                &mut edge_set,
                note_id,
                tag_node_id,
                EdgeKind::Tag,
                None,
            );
        }

        let node = &mut graph.nodes[note_id.0];
        node.title = parsed.title;
        node.aliases = parsed.aliases;
        node.tags = parsed.tags;
        node.headings = parsed.headings;

        parsed_links.push((note_id, parsed.links));
    }

    // Pass 2: Resolve wikilinks and Markdown links using full workspace metadata (including aliases).
    let resolver = LinkResolver::build(&graph, &file_node_ids, &extensions);
    let mut unresolved_ids: HashMap<String, NodeId> = HashMap::new();

    for (note_id, links) in parsed_links {
        let note_key = graph.node(note_id).key.clone();
        let source_dir = parent_dir_str(&note_key);

        for link in links {
            let raw_target = link.target.replace('\\', "/");
            let trimmed = raw_target.trim();
            if trimmed.is_empty() {
                continue;
            }

            match link.syntax {
                LinkSyntax::Wikilink => {
                    let target_id = resolver
                        .resolve_wikilink(&graph, source_dir, trimmed)
                        .unwrap_or_else(|| {
                            get_or_create_unresolved(&mut graph, &mut unresolved_ids, trimmed)
                        });
                    add_edge(
                        &mut graph,
                        &mut edge_set,
                        note_id,
                        target_id,
                        EdgeKind::Wikilink,
                        Some(link.line),
                    );
                }
                LinkSyntax::Markdown => {
                    let Some(rel_target) = resolve_relative_link_path(source_dir, trimmed) else {
                        continue;
                    };
                    if rel_target.is_empty() {
                        continue;
                    }
                    if let Some(target_id) = resolver.resolve_exact(&rel_target) {
                        add_edge(
                            &mut graph,
                            &mut edge_set,
                            note_id,
                            target_id,
                            EdgeKind::MarkdownLink,
                            Some(link.line),
                        );
                    } else if is_note_like_path(&rel_target, &extensions) {
                        let target_id =
                            get_or_create_unresolved(&mut graph, &mut unresolved_ids, &rel_target);
                        add_edge(
                            &mut graph,
                            &mut edge_set,
                            note_id,
                            target_id,
                            EdgeKind::MarkdownLink,
                            Some(link.line),
                        );
                    }
                }
            }
        }
    }

    let mut folder_names: Vec<String> = folder_name_set.into_iter().collect();
    folder_names.sort();
    graph.folder_names = folder_names;

    let obsidian_defaults = parse_obsidian_graph_defaults(&root);
    if let Some(defaults) = &obsidian_defaults {
        graph.color_groups.clone_from(&defaults.color_groups);
    }

    Ok(ScanResult {
        graph,
        obsidian_defaults,
    })
}

fn normalize_extensions(exts: &[String]) -> Vec<String> {
    let mut normalized: Vec<String> = exts
        .iter()
        .map(|e| e.trim().trim_start_matches('.').to_ascii_lowercase())
        .filter(|e| !e.is_empty())
        .collect();
    if normalized.is_empty() {
        normalized = DEFAULT_EXTENSIONS.iter().map(|s| (*s).to_string()).collect();
    }
    normalized.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
    normalized.dedup();
    normalized
}

fn strip_note_extension(file_name: &str, extensions: &[String]) -> Option<String> {
    let lower = file_name.to_ascii_lowercase();
    for ext in extensions {
        let suffix_len = ext.len() + 1;
        if lower.len() > suffix_len
            && lower.ends_with(ext.as_str())
            && lower.as_bytes()[lower.len() - suffix_len] == b'.'
        {
            return Some(file_name[..file_name.len() - suffix_len].to_string());
        }
    }
    None
}

fn is_note_like_path(rel_path: &str, extensions: &[String]) -> bool {
    let base = rel_path.rsplit('/').next().unwrap_or(rel_path);
    if strip_note_extension(base, extensions).is_some() {
        return true;
    }
    !base.contains('.')
}

fn push_node(graph: &mut WorkspaceGraph, mut node: Node) -> NodeId {
    let id = NodeId(graph.nodes.len());
    node.id = id;
    graph.by_key.insert(node.key.clone(), id);
    graph.nodes.push(node);
    id
}

fn get_or_create_unresolved(
    graph: &mut WorkspaceGraph,
    unresolved_ids: &mut HashMap<String, NodeId>,
    target: &str,
) -> NodeId {
    let lower = target.to_lowercase();
    *unresolved_ids.entry(lower.clone()).or_insert_with(|| {
        push_node(
            graph,
            Node {
                id: NodeId(0),
                key: format!("unresolved:{lower}"),
                title: target.to_string(),
                stem: target.to_string(),
                kind: NodeKind::Unresolved,
                rel_path: None,
                abs_path: None,
                top_folder: None,
                aliases: Vec::new(),
                tags: Vec::new(),
                headings: Vec::new(),
            },
        )
    })
}

fn add_edge(
    graph: &mut WorkspaceGraph,
    edge_set: &mut HashSet<(NodeId, NodeId, EdgeKind)>,
    source: NodeId,
    target: NodeId,
    kind: EdgeKind,
    line: Option<usize>,
) {
    if source == target {
        return;
    }
    if edge_set.insert((source, target, kind)) {
        graph.edges.push(Edge {
            source,
            target,
            kind,
            line,
        });
    }
}

fn path_to_slash_string(path: &Path) -> String {
    let mut parts = Vec::new();
    for comp in path.components() {
        if let Component::Normal(os) = comp {
            parts.push(os.to_string_lossy().into_owned());
        }
    }
    parts.join("/")
}

fn first_component_string(path: &Path) -> Option<String> {
    path.components().find_map(|c| match c {
        Component::Normal(os) => Some(os.to_string_lossy().into_owned()),
        _ => None,
    })
}

fn top_folder_for_file(rel_path: &Path) -> Option<String> {
    let mut comps = rel_path.components().filter_map(|c| match c {
        Component::Normal(os) => Some(os.to_string_lossy().into_owned()),
        _ => None,
    });
    let first = comps.next()?;
    comps.next()?;
    Some(first)
}

fn parent_dir_str(key: &str) -> &str {
    match key.rsplit_once('/') {
        Some((dir, _)) => dir,
        None => "",
    }
}

fn note_key_without_ext(key: &str, stem: &str) -> String {
    match key.rsplit_once('/') {
        Some((dir, _)) => format!("{dir}/{stem}"),
        None => stem.to_string(),
    }
}

struct LinkResolver {
    extensions: Vec<String>,
    by_rel_lower: HashMap<String, NodeId>,
    by_note_key_lower: HashMap<String, Vec<NodeId>>,
    by_stem_lower: HashMap<String, Vec<NodeId>>,
    by_alias_lower: HashMap<String, Vec<NodeId>>,
    file_entries: Vec<(NodeId, String, String)>,
}

impl LinkResolver {
    fn build(graph: &WorkspaceGraph, file_node_ids: &[NodeId], extensions: &[String]) -> Self {
        let mut by_rel_lower = HashMap::with_capacity(file_node_ids.len());
        let mut by_note_key_lower: HashMap<String, Vec<NodeId>> = HashMap::new();
        let mut by_stem_lower: HashMap<String, Vec<NodeId>> = HashMap::new();
        let mut by_alias_lower: HashMap<String, Vec<NodeId>> = HashMap::new();
        let mut file_entries = Vec::with_capacity(file_node_ids.len());

        for &id in file_node_ids {
            let node = graph.node(id);
            let key_lower = node.key.to_lowercase();
            let note_key_lower = if node.kind == NodeKind::Note {
                note_key_without_ext(&node.key, &node.stem).to_lowercase()
            } else {
                key_lower.clone()
            };

            by_rel_lower.entry(key_lower.clone()).or_insert(id);
            if node.kind == NodeKind::Note {
                by_note_key_lower
                    .entry(note_key_lower.clone())
                    .or_default()
                    .push(id);
            }
            file_entries.push((id, key_lower.clone(), note_key_lower));

            let file_name_lower = key_lower.rsplit('/').next().unwrap_or(&key_lower);
            by_stem_lower
                .entry(file_name_lower.to_string())
                .or_default()
                .push(id);

            if node.kind == NodeKind::Note {
                let stem_lower = node.stem.to_lowercase();
                if !stem_lower.is_empty() && stem_lower != file_name_lower {
                    by_stem_lower.entry(stem_lower).or_default().push(id);
                }
                for alias in &node.aliases {
                    let alias_lower = alias.to_lowercase();
                    if !alias_lower.is_empty() {
                        by_alias_lower.entry(alias_lower).or_default().push(id);
                    }
                }
            }
        }

        Self {
            extensions: extensions.to_vec(),
            by_rel_lower,
            by_note_key_lower,
            by_stem_lower,
            by_alias_lower,
            file_entries,
        }
    }

    fn resolve_exact(&self, rel_path: &str) -> Option<NodeId> {
        let lower = rel_path.to_lowercase();
        if let Some(&id) = self.by_rel_lower.get(&lower) {
            return Some(id);
        }
        for ext in &self.extensions {
            let with_ext = format!("{lower}.{ext}");
            if let Some(&id) = self.by_rel_lower.get(&with_ext) {
                return Some(id);
            }
        }
        None
    }

    fn resolve_wikilink(
        &self,
        graph: &WorkspaceGraph,
        source_dir: &str,
        raw_target: &str,
    ) -> Option<NodeId> {
        let normalized_rel = if raw_target.starts_with("./") || raw_target.starts_with("../") {
            resolve_relative_link_path(source_dir, raw_target)
        } else {
            normalize_workspace_path(raw_target)
        };

        // 1. Exact relative path (with or without extension) or extensionless note key.
        if let Some(ref norm) = normalized_rel {
            if let Some(id) = self.resolve_exact(norm) {
                return Some(id);
            }
            let norm_lower = norm.to_lowercase();
            if let Some(cands) = self.by_note_key_lower.get(&norm_lower)
                && let Some(best) = pick_best_candidate(graph, source_dir, cands)
            {
                return Some(best);
            }
        }

        let target = normalized_rel.as_deref().unwrap_or(raw_target);
        let target_lower = target.to_lowercase();

        // 2. Case-insensitive stem / filename, then frontmatter alias (unslashed targets,
        // matching `mdw.nvim/lua/mdw/resolve.lua`).
        if !target_lower.contains('/') {
            if let Some(cands) = self.by_stem_lower.get(&target_lower)
                && let Some(best) = pick_best_candidate(graph, source_dir, cands)
            {
                return Some(best);
            }
            if let Some(cands) = self.by_alias_lower.get(&target_lower)
                && let Some(best) = pick_best_candidate(graph, source_dir, cands)
            {
                return Some(best);
            }
        }

        // 3. Path suffix match (`sub/name` matching `a/sub/name.md`).
        let suffix = format!("/{target_lower}");
        let mut suffix_cands = Vec::new();
        for (id, key_lower, note_key_lower) in &self.file_entries {
            if key_lower.ends_with(&suffix) || note_key_lower.ends_with(&suffix) {
                suffix_cands.push(*id);
            }
        }
        pick_best_candidate(graph, source_dir, &suffix_cands)
    }
}

fn pick_best_candidate(
    graph: &WorkspaceGraph,
    source_dir: &str,
    cands: &[NodeId],
) -> Option<NodeId> {
    cands.iter().copied().min_by(|&a, &b| {
        let na = graph.node(a);
        let nb = graph.node(b);
        let note_a = na.kind == NodeKind::Note;
        let note_b = nb.kind == NodeKind::Note;
        let same_a = parent_dir_str(&na.key).eq_ignore_ascii_case(source_dir);
        let same_b = parent_dir_str(&nb.key).eq_ignore_ascii_case(source_dir);
        (!note_a)
            .cmp(&(!note_b))
            .then_with(|| (!same_a).cmp(&(!same_b)))
            .then_with(|| na.key.len().cmp(&nb.key.len()))
            .then_with(|| na.key.cmp(&nb.key))
    })
}

fn normalize_workspace_path(path: &str) -> Option<String> {
    let slash = path.replace('\\', "/");
    let trimmed = slash.trim().trim_start_matches('/');
    let mut stack: Vec<&str> = Vec::new();
    for seg in trimmed.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                stack.pop()?;
            }
            other => stack.push(other),
        }
    }
    Some(stack.join("/"))
}

fn resolve_relative_link_path(source_dir: &str, dest: &str) -> Option<String> {
    let slash = dest.replace('\\', "/");
    let trimmed = slash.trim();
    if trimmed.is_empty() || trimmed.starts_with('/') {
        return None;
    }
    let mut stack: Vec<&str> = if source_dir.is_empty() {
        Vec::new()
    } else {
        source_dir.split('/').collect()
    };
    for seg in trimmed.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                stack.pop()?;
            }
            other => stack.push(other),
        }
    }
    Some(stack.join("/"))
}

fn parse_color_group(group: &Value) -> Option<ColorGroup> {
    let query = group.get("query")?.as_str()?.trim();
    let color = group.get("color")?;
    if query.is_empty() {
        return None;
    }
    if let Some(alpha) = color.get("a")
        && alpha.as_f64()? <= 0.0
    {
        return None;
    }
    let rgb = u32::try_from(color.get("rgb")?.as_u64()?).ok()?;
    Some(ColorGroup {
        query: query.to_owned(),
        rgb: (
            ((rgb >> 16) & 0xff) as u8,
            ((rgb >> 8) & 0xff) as u8,
            (rgb & 0xff) as u8,
        ),
    })
}

fn parse_obsidian_graph_defaults(root: &Path) -> Option<ObsidianGraphDefaults> {
    let graph_json = root.join(".obsidian").join("graph.json");
    let raw = fs::read_to_string(graph_json).ok()?;
    let val: Value = serde_json::from_str(&raw).ok()?;
    let obj = val.as_object()?;

    let get_bool = |k: &str| obj.get(k).and_then(Value::as_bool);
    let get_f32 = |k: &str| {
        obj.get(k)
            .and_then(Value::as_f64)
            .map(|x| x as f32)
            .filter(|x| x.is_finite())
    };

    Some(ObsidianGraphDefaults {
        show_tags: get_bool("showTags"),
        show_attachments: get_bool("showAttachments"),
        hide_unresolved: get_bool("hideUnresolved"),
        show_orphans: get_bool("showOrphans"),
        show_arrow: get_bool("showArrow"),
        search: obj.get("search").and_then(Value::as_str).map(String::from),
        color_groups: obj
            .get("colorGroups")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(parse_color_group)
            .collect(),
        center_strength: get_f32("centerStrength"),
        repel_strength: get_f32("repelStrength"),
        link_strength: get_f32("linkStrength"),
        link_distance: get_f32("linkDistance"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(unix)]
    use std::os::unix::fs::symlink;
    use tempfile::TempDir;

    fn write_file(root: &Path, rel: &str, content: &str) {
        let path = root.join(rel);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(path, content).unwrap();
    }

    #[test]
    fn scans_nested_dirs_skips_ignored_and_handles_extensions() {
        let dir = TempDir::new().unwrap();
        write_file(dir.path(), "index.md", "# Home\n[[guide]] [pic](assets/logo.png)\n");
        write_file(dir.path(), "docs/guide.mdx", "---\ntitle: User Guide\n---\n# Body\n");
        write_file(dir.path(), "docs/extra.markdown", "# Extra\n");
        write_file(dir.path(), "assets/logo.png", "PNG");
        write_file(dir.path(), ".hidden/secret.md", "# Secret");
        write_file(dir.path(), "node_modules/pkg/readme.md", "# NM");
        write_file(dir.path(), "target/out.md", "# Target");

        let res = scan_workspace(dir.path(), &ScanOptions::default()).unwrap();
        let g = &res.graph;

        assert!(g.by_key.contains_key("folder:."));
        assert!(g.by_key.contains_key("folder:docs"));
        assert!(g.by_key.contains_key("index.md"));
        assert!(g.by_key.contains_key("docs/guide.mdx"));
        assert!(g.by_key.contains_key("docs/extra.markdown"));
        assert!(g.by_key.contains_key("assets/logo.png"));
        assert!(!g.by_key.contains_key(".hidden/secret.md"));
        assert!(!g.by_key.contains_key("node_modules/pkg/readme.md"));
        assert!(!g.by_key.contains_key("target/out.md"));

        let guide = g.node(g.by_key["docs/guide.mdx"]);
        assert_eq!(guide.kind, NodeKind::Note);
        assert_eq!(guide.title, "User Guide");
        assert_eq!(guide.stem, "guide");

        let index_id = g.by_key["index.md"];
        let guide_id = g.by_key["docs/guide.mdx"];
        let logo_id = g.by_key["assets/logo.png"];
        assert!(g.edges.iter().any(|e| {
            e.source == index_id && e.target == guide_id && e.kind == EdgeKind::Wikilink && e.line == Some(2)
        }));
        assert!(g.edges.iter().any(|e| {
            e.source == index_id && e.target == logo_id && e.kind == EdgeKind::MarkdownLink
        }));
    }

    #[test]
    fn resolves_aliases_and_creates_deduplicated_unresolved_nodes_and_tags() {
        let dir = TempDir::new().unwrap();
        write_file(
            dir.path(),
            "finance/budget.md",
            "---\ntitle: Annual Budget\naliases:\n  - Yearly Plan\ntags: [Finance, Planning]\n---\n",
        );
        write_file(
            dir.path(),
            "hub.md",
            "See [[yearly plan]] and [[Yearly Plan]] and [[Future Note]] and [[future note]] #finance\n",
        );

        let res = scan_workspace(dir.path(), &ScanOptions::default()).unwrap();
        let g = &res.graph;

        let hub_id = g.by_key["hub.md"];
        let budget_id = g.by_key["finance/budget.md"];
        let unresolved_id = g.by_key["unresolved:future note"];
        let tag_id = g.by_key["#finance"];

        assert_eq!(g.node(unresolved_id).kind, NodeKind::Unresolved);
        assert_eq!(g.node(unresolved_id).title, "Future Note");
        assert_eq!(g.node(tag_id).kind, NodeKind::Tag);

        let wiki_to_budget: Vec<_> = g
            .edges
            .iter()
            .filter(|e| e.source == hub_id && e.target == budget_id && e.kind == EdgeKind::Wikilink)
            .collect();
        assert_eq!(wiki_to_budget.len(), 1);

        let wiki_to_unresolved: Vec<_> = g
            .edges
            .iter()
            .filter(|e| {
                e.source == hub_id && e.target == unresolved_id && e.kind == EdgeKind::Wikilink
            })
            .collect();
        assert_eq!(wiki_to_unresolved.len(), 1);

        assert!(g
            .edges
            .iter()
            .any(|e| e.source == hub_id && e.target == tag_id && e.kind == EdgeKind::Tag));
        assert!(g
            .edges
            .iter()
            .any(|e| e.source == budget_id && e.target == tag_id && e.kind == EdgeKind::Tag));
    }

    #[test]
    fn parses_obsidian_graph_json_defaults() {
        let dir = TempDir::new().unwrap();
        write_file(dir.path(), "a.md", "# A\n");
        write_file(
            dir.path(),
            ".obsidian/graph.json",
            r#"{
                "showTags": true,
                "showAttachments": false,
                "hideUnresolved": true,
                "showOrphans": false,
                "showArrow": true,
                "search": "path:docs",
                "centerStrength": 0.25,
                "repelStrength": 12.5,
                "linkStrength": 0.8,
                "linkDistance": 180,
                "colorGroups": [
                    { "query": "tag:#rust", "color": { "a": 1, "rgb": 16733525 } },
                    { "query": "path:hidden", "color": { "a": 0, "rgb": 255 } }
                ]
            }"#,
        );

        let res = scan_workspace(dir.path(), &ScanOptions::default()).unwrap();
        let defs = res.obsidian_defaults.expect("obsidian defaults");
        assert_eq!(defs.show_tags, Some(true));
        assert_eq!(defs.show_attachments, Some(false));
        assert_eq!(defs.hide_unresolved, Some(true));
        assert_eq!(defs.show_orphans, Some(false));
        assert_eq!(defs.show_arrow, Some(true));
        assert_eq!(defs.search.as_deref(), Some("path:docs"));
        assert_eq!(defs.center_strength, Some(0.25));
        assert_eq!(defs.repel_strength, Some(12.5));
        assert_eq!(defs.link_strength, Some(0.8));
        assert_eq!(defs.link_distance, Some(180.0));
        assert_eq!(
            res.graph.color_groups,
            vec![ColorGroup {
                query: "tag:#rust".to_string(),
                rgb: (0xff, 0x55, 0x55),
            }]
        );
    }

    #[cfg(unix)]
    #[test]
    fn guards_against_symlink_directory_cycles() {
        let dir = TempDir::new().unwrap();
        write_file(dir.path(), "sub/note.md", "# Note\n");
        symlink(dir.path(), dir.path().join("sub/loop")).unwrap();

        let res = scan_workspace(dir.path(), &ScanOptions::default()).unwrap();
        assert!(res.graph.by_key.contains_key("sub/note.md"));
        assert!(!res.graph.by_key.contains_key("folder:sub/loop"));
    }

    #[test]
    fn read_note_preview_truncates_lines_and_strips_crlf() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("note.md");
        fs::write(&path, "line 1\r\nline 2\r\nline 3\r\n").unwrap();
        assert_eq!(read_note_preview(&path, 2).unwrap(), "line 1\nline 2");
        assert_eq!(read_note_preview(&path, 0).unwrap(), "");
    }
}
