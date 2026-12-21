//! Pure Markdown and YAML-subset frontmatter parser matching `mdw.nvim/lua/mdw/scan.lua`.

use std::borrow::Cow;
use std::collections::HashSet;

use crate::model::Heading;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LinkSyntax {
    Wikilink,
    Markdown,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedLink {
    pub line: usize,
    pub syntax: LinkSyntax,
    pub embed: bool,
    pub target: String,
    pub heading: Option<String>,
    pub block: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedNote {
    pub title: String,
    pub aliases: Vec<String>,
    pub tags: Vec<String>,
    pub headings: Vec<Heading>,
    pub links: Vec<ParsedLink>,
}

#[derive(Default)]
struct Frontmatter {
    title: Option<String>,
    aliases: Vec<String>,
    tags: Vec<String>,
}

#[derive(Debug, PartialEq, Eq)]
enum Scalar {
    String(String),
    Other,
    BadQuote,
}

/// Parses Markdown content into title, aliases, tags, headings, and internal links.
///
/// Title precedence matches `mdw.nvim`: frontmatter `title` -> first ATX heading -> `stem`.
pub fn parse_markdown(text: &str, stem: &str) -> ParsedNote {
    let stripped = text.strip_prefix('\u{feff}').unwrap_or(text);
    let normalized: Cow<'_, str> = if stripped.contains('\r') {
        Cow::Owned(stripped.replace("\r\n", "\n").replace('\r', "\n"))
    } else {
        Cow::Borrowed(stripped)
    };

    let lines: Vec<&str> = normalized.split('\n').collect();
    let mut body_from = 0usize;
    let mut frontmatter = Frontmatter::default();

    if lines.first().is_some_and(|line| line.trim() == "---")
        && let Some(close_rel) = lines[1..]
            .iter()
            .position(|line| matches!(line.trim(), "---" | "..."))
    {
        let closing = 1 + close_rel;
        if let Some(parsed) = parse_frontmatter(&lines[1..closing]) {
            frontmatter = parsed;
            body_from = closing + 1;
        } else {
            // Skip malformed frontmatter block rather than leaking YAML into body parsing.
            body_from = closing + 1;
        }
    }

    let mut tags = Vec::new();
    let mut seen_tags = HashSet::new();
    for tag in frontmatter.tags {
        add_unique(&mut tags, &mut seen_tags, tag);
    }

    let mut headings = Vec::new();
    let mut links = Vec::new();
    let mut first_heading: Option<String> = None;
    let mut fence: Option<(char, usize)> = None;

    for (idx, &line) in lines.iter().enumerate().skip(body_from) {
        let lnum = idx + 1;
        if let Some((fc, flen)) = fence {
            if fence_closes(line, fc, flen) {
                fence = None;
            }
            continue;
        }
        if let Some(opened) = fence_open(line) {
            fence = Some(opened);
            continue;
        }

        if let Some((text, level)) = heading_parts(line) {
            if first_heading.is_none() {
                first_heading = Some(text.clone());
            }
            headings.push(Heading {
                level,
                text,
                line: lnum,
            });
        }

        links_in_line(line, lnum, &mut links);
        for tag in tags_in_line(line) {
            add_unique(&mut tags, &mut seen_tags, tag);
        }
    }

    let title = frontmatter
        .title
        .or(first_heading)
        .unwrap_or_else(|| stem.to_string());

    ParsedNote {
        title,
        aliases: frontmatter.aliases,
        tags,
        headings,
        links,
    }
}

fn add_unique(list: &mut Vec<String>, seen: &mut HashSet<String>, value: String) {
    if value.is_empty() {
        return;
    }
    let key = value.to_lowercase();
    if seen.insert(key) {
        list.push(value);
    }
}

fn parse_scalar(raw: &str) -> Option<Scalar> {
    let raw = raw.trim();
    if raw.is_empty() {
        return None;
    }

    let first = raw.as_bytes()[0];
    if first == b'"' || first == b'\'' {
        if raw.len() < 2 || raw.as_bytes()[raw.len() - 1] != first {
            return Some(Scalar::BadQuote);
        }
        let inner = &raw[1..raw.len() - 1];
        if first == b'"' {
            let mut out = String::with_capacity(inner.len());
            let mut chars = inner.chars();
            while let Some(ch) = chars.next() {
                if ch == '\\' {
                    match chars.next() {
                        Some('"') => out.push('"'),
                        Some('\\') => out.push('\\'),
                        Some(other) => {
                            out.push('\\');
                            out.push(other);
                        }
                        None => out.push('\\'),
                    }
                } else {
                    out.push(ch);
                }
            }
            return Some(Scalar::String(out));
        }
        return Some(Scalar::String(inner.to_string()));
    }

    let lower = raw.to_ascii_lowercase();
    if matches!(
        lower.as_str(),
        "true" | "false" | "yes" | "no" | "on" | "off" | "null" | "~"
    ) || is_yaml_number(raw)
    {
        return Some(Scalar::Other);
    }

    Some(Scalar::String(raw.to_string()))
}

fn is_yaml_number(raw: &str) -> bool {
    let s = raw.strip_prefix('-').unwrap_or(raw);
    if s.is_empty() {
        return false;
    }
    if let Some(frac) = s.strip_prefix('.') {
        return !frac.is_empty() && frac.bytes().all(|b| b.is_ascii_digit());
    }
    let mut parts = s.split('.');
    let whole = parts.next().unwrap_or("");
    if whole.is_empty() || !whole.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    match parts.next() {
        None => true,
        Some(frac) => parts.next().is_none() && frac.bytes().all(|b| b.is_ascii_digit()),
    }
}

fn parse_flow(inner: &str) -> Option<Vec<Scalar>> {
    let mut items = Vec::new();
    let mut buf = String::new();
    let mut quote: Option<char> = None;
    let mut chars = inner.chars().peekable();

    let push_buf = |buf: &mut String, items: &mut Vec<Scalar>| -> bool {
        let text = buf.trim().to_string();
        buf.clear();
        if text.is_empty() {
            return true;
        }
        match parse_scalar(&text) {
            Some(Scalar::BadQuote) => false,
            Some(scalar) => {
                items.push(scalar);
                true
            }
            None => true,
        }
    };

    while let Some(ch) = chars.next() {
        if let Some(q) = quote {
            if ch == '\\' && q == '"' {
                buf.push(ch);
                if let Some(next) = chars.next() {
                    buf.push(next);
                }
            } else if ch == q {
                buf.push(ch);
                quote = None;
            } else {
                buf.push(ch);
            }
        } else if ch == '"' || ch == '\'' {
            quote = Some(ch);
            buf.push(ch);
        } else if ch == ',' {
            if !push_buf(&mut buf, &mut items) {
                return None;
            }
        } else {
            buf.push(ch);
        }
    }

    if quote.is_some() || !push_buf(&mut buf, &mut items) {
        return None;
    }
    Some(items)
}

fn clean_tag(value: &str) -> Option<String> {
    let tag = value
        .trim_start_matches('#')
        .trim_end_matches(['/', '-']);
    if tag.is_empty() || tag.contains("//") {
        return None;
    }
    let mut chars = tag.chars();
    let first = chars.next()?;
    if !(first.is_alphanumeric() || first == '_') {
        return None;
    }
    if !chars.all(|c| c.is_alphanumeric() || matches!(c, '_' | '-' | '/')) {
        return None;
    }
    Some(tag.to_string())
}

fn add_tag_value(
    tags: &mut Vec<String>,
    seen: &mut HashSet<String>,
    value: &str,
    split_words: bool,
) {
    if split_words {
        for part in value.split(|c: char| c == ',' || c.is_whitespace()) {
            if let Some(tag) = clean_tag(part) {
                add_unique(tags, seen, tag);
            }
        }
    } else if let Some(tag) = clean_tag(value) {
        add_unique(tags, seen, tag);
    }
}

fn split_frontmatter_key_value(line: &str) -> Option<(&str, &str)> {
    let trimmed = line.trim_start();
    let colon = trimmed.find(':')?;
    let key = trimmed[..colon].trim_end();
    if key.is_empty()
        || !key
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
    {
        return None;
    }
    Some((key, trimmed[colon + 1..].trim()))
}

fn match_list_item(line: &str) -> Option<&str> {
    let trimmed = line.trim_start();
    let rest = trimmed.strip_prefix('-')?;
    if rest.is_empty() || rest.starts_with(char::is_whitespace) {
        Some(rest.trim())
    } else {
        None
    }
}

fn parse_frontmatter(lines: &[&str]) -> Option<Frontmatter> {
    let mut data = Frontmatter::default();
    let mut alias_seen = HashSet::new();
    let mut tag_seen = HashSet::new();
    let mut current: Option<String> = None;
    let mut list_mode = false;
    let mut skip_indent: Option<usize> = None;

    for &line in lines {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }

        let indent = line.len() - line.trim_start().len();
        if let Some(base_indent) = skip_indent {
            if indent > base_indent {
                continue;
            }
            skip_indent = None;
        }

        if let Some(item) = match_list_item(line) {
            if !list_mode {
                continue;
            }
            if !item.is_empty() {
                match parse_scalar(item) {
                    Some(Scalar::String(scalar)) => match current.as_deref() {
                        Some("alias" | "aliases") => {
                            add_unique(&mut data.aliases, &mut alias_seen, scalar);
                        }
                        Some("tag" | "tags") => {
                            add_tag_value(&mut data.tags, &mut tag_seen, &scalar, false);
                        }
                        _ => {}
                    },
                    Some(Scalar::BadQuote) => return None,
                    _ => {}
                }
            }
            continue;
        }

        let Some((key, value)) = split_frontmatter_key_value(line) else {
            current = None;
            list_mode = false;
            continue;
        };

        let lowered = key.to_ascii_lowercase();
        if matches!(value, "|" | ">" | "|+" | "|-" | ">+" | ">-") {
            current = None;
            list_mode = false;
            skip_indent = Some(indent);
            continue;
        }

        current = Some(lowered.clone());
        if value.is_empty() {
            list_mode = true;
        } else if value.starts_with('[') {
            list_mode = false;
            if !value.ends_with(']') {
                return None;
            }
            let flow = parse_flow(&value[1..value.len() - 1])?;
            if lowered == "title" {
                data.title = None;
            }
            for entry in flow {
                if let Scalar::String(scalar) = entry {
                    match lowered.as_str() {
                        "alias" | "aliases" => {
                            add_unique(&mut data.aliases, &mut alias_seen, scalar);
                        }
                        "tag" | "tags" => {
                            add_tag_value(&mut data.tags, &mut tag_seen, &scalar, false);
                        }
                        _ => {}
                    }
                }
            }
        } else {
            list_mode = false;
            match parse_scalar(value) {
                Some(Scalar::BadQuote) => return None,
                Some(Scalar::String(scalar)) => match lowered.as_str() {
                    "title" => data.title = Some(scalar),
                    "alias" | "aliases" => {
                        add_unique(&mut data.aliases, &mut alias_seen, scalar);
                    }
                    "tag" | "tags" => {
                        add_tag_value(&mut data.tags, &mut tag_seen, &scalar, true);
                    }
                    _ => {}
                },
                Some(Scalar::Other) | None => {
                    if lowered == "title" {
                        data.title = None;
                    }
                }
            }
        }
    }

    Some(data)
}

fn leading_ws_len(line: &str) -> usize {
    line.len() - line.trim_start().len()
}

fn fence_open(line: &str) -> Option<(char, usize)> {
    let indent = leading_ws_len(line);
    if indent >= 4 {
        return None;
    }
    let rest = &line[indent..];
    let first = rest.chars().next()?;
    if first != '`' && first != '~' {
        return None;
    }
    let count = rest.chars().take_while(|&c| c == first).count();
    if count < 3 {
        return None;
    }
    if first == '`' && rest[count..].contains('`') {
        return None;
    }
    Some((first, count))
}

fn fence_closes(line: &str, fc: char, flen: usize) -> bool {
    let indent = leading_ws_len(line);
    if indent >= 4 {
        return false;
    }
    let rest = &line[indent..];
    let count = rest.chars().take_while(|&c| c == fc).count();
    count >= flen && rest[count..].trim().is_empty()
}

fn heading_parts(line: &str) -> Option<(String, u8)> {
    let indent = leading_ws_len(line);
    if indent >= 4 {
        return None;
    }
    let rest = &line[indent..];
    let hashes = rest.bytes().take_while(|&b| b == b'#').count();
    if !(1..=6).contains(&hashes) {
        return None;
    }
    let after_hashes = &rest[hashes..];
    if !after_hashes.starts_with(char::is_whitespace) {
        return None;
    }
    let mut text = after_hashes.trim();
    loop {
        let next = strip_trailing_atx_hashes(strip_trailing_block_id(text));
        if next.len() == text.len() {
            break;
        }
        text = next;
    }
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    Some((text.to_string(), hashes as u8))
}

fn strip_trailing_block_id(text: &str) -> &str {
    let trimmed = text.trim_end();
    let Some(pos) = trimmed.rfind('^') else {
        return trimmed;
    };
    let id_part = &trimmed[pos + 1..];
    if id_part.is_empty()
        || !id_part
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
    {
        return trimmed;
    }
    let before = &trimmed[..pos];
    if before.ends_with(char::is_whitespace) {
        before.trim_end()
    } else {
        trimmed
    }
}

fn strip_trailing_atx_hashes(text: &str) -> &str {
    let trimmed = text.trim_end();
    let without_hashes = trimmed.trim_end_matches('#');
    if without_hashes.len() < trimmed.len() && without_hashes.ends_with(char::is_whitespace) {
        without_hashes.trim_end()
    } else {
        trimmed
    }
}

fn count_byte_run(bytes: &[u8], start: usize, target: u8) -> usize {
    let mut n = 0;
    while start + n < bytes.len() && bytes[start + n] == target {
        n += 1;
    }
    n
}

fn find_closing_backticks(bytes: &[u8], mut i: usize, tick_count: usize) -> Option<usize> {
    while i < bytes.len() {
        if bytes[i] == b'`' {
            let run = count_byte_run(bytes, i, b'`');
            if run == tick_count {
                return Some(i + run);
            }
            i += run;
        } else {
            i += 1;
        }
    }
    None
}

fn code_spans(line: &str) -> Vec<(usize, usize)> {
    let bytes = line.as_bytes();
    let n = bytes.len();
    let mut spans = Vec::new();
    let mut i = 0;
    while i < n {
        if bytes[i] == b'`' {
            let ticks = count_byte_run(bytes, i, b'`');
            if let Some(end) = find_closing_backticks(bytes, i + ticks, ticks) {
                spans.push((i, end));
                i = end;
            } else {
                spans.push((i, n));
                break;
            }
        } else {
            i += 1;
        }
    }
    spans
}

fn in_spans(spans: &[(usize, usize)], pos: usize) -> bool {
    spans.iter().any(|&(s, e)| pos >= s && pos < e)
}

fn next_char_len(s: &str, idx: usize) -> usize {
    s[idx..].chars().next().map_or(1, char::len_utf8)
}

fn decode_pct(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn split_target(raw: &str) -> (String, Option<String>, Option<String>) {
    let decoded = decode_pct(raw.trim());
    let Some((base, rest)) = decoded.split_once('#') else {
        return (decoded, None, None);
    };
    let base = base.trim().to_string();
    if let Some(block) = rest.strip_prefix('^') {
        let block = block.trim();
        (
            base,
            None,
            (!block.is_empty()).then(|| block.to_string()),
        )
    } else {
        let heading = rest.trim();
        (
            base,
            (!heading.is_empty()).then(|| heading.to_string()),
            None,
        )
    }
}

fn is_external_dest(dest: &str) -> bool {
    let lower = dest.trim().to_ascii_lowercase();
    if lower.starts_with("mailto:")
        || lower.starts_with("data:")
        || lower.starts_with("javascript:")
        || lower.starts_with("tel:")
    {
        return true;
    }
    if let Some(pos) = lower.find("://") {
        let scheme = &lower[..pos];
        if !scheme.is_empty()
            && scheme.as_bytes()[0].is_ascii_alphabetic()
            && scheme
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
        {
            return true;
        }
    }
    false
}

/// Parses a Markdown link `[label](dest)` starting at `start` (`[`).
/// Returns `(label, destination, next_byte_index)`.
fn parse_markdown_link_at<'a>(
    line: &'a str,
    start: usize,
    spans: &[(usize, usize)],
) -> Option<(&'a str, String, usize)> {
    let bytes = line.as_bytes();
    let n = bytes.len();
    let mut i = start + 1;
    let mut bracket_depth = 1usize;

    while i < n && bracket_depth > 0 {
        if in_spans(spans, i) {
            i += 1;
            continue;
        }
        match bytes[i] {
            b'\\' => {
                i += 1;
                if i < n {
                    i += next_char_len(line, i);
                }
            }
            b'[' => {
                bracket_depth += 1;
                i += 1;
            }
            b']' => {
                bracket_depth -= 1;
                if bracket_depth == 0 {
                    break;
                }
                i += 1;
            }
            _ => i += next_char_len(line, i),
        }
    }

    if bracket_depth != 0 || i + 1 >= n || bytes[i + 1] != b'(' {
        return None;
    }

    let label = &line[start + 1..i];
    let mut j = i + 2;
    while j < n && bytes[j].is_ascii_whitespace() {
        j += 1;
    }
    if j >= n {
        return None;
    }

    if bytes[j] == b'<' {
        let dest_start = j + 1;
        let mut k = dest_start;
        while k < n && bytes[k] != b'>' {
            if bytes[k] == b'\\' && k + 1 < n {
                k += 2;
            } else {
                k += 1;
            }
        }
        if k >= n {
            return None;
        }
        let raw_dest = &line[dest_start..k];
        let mut close = k + 1;
        let mut quote: Option<u8> = None;
        while close < n {
            let b = bytes[close];
            if let Some(q) = quote {
                if b == b'\\' && close + 1 < n {
                    close += 2;
                    continue;
                }
                if b == q {
                    quote = None;
                }
            } else if b == b'"' || b == b'\'' {
                quote = Some(b);
            } else if b == b')' {
                return Some((label, raw_dest.to_string(), close + 1));
            }
            close += 1;
        }
        None
    } else {
        let dest_start = j;
        let mut paren_depth = 1usize;
        let mut k = j;
        let mut quote: Option<u8> = None;

        while k < n && paren_depth > 0 {
            let b = bytes[k];
            if let Some(q) = quote {
                if b == b'\\' && k + 1 < n {
                    k += 2;
                    continue;
                }
                if b == q {
                    quote = None;
                }
                k += 1;
            } else {
                match b {
                    b'\\' if k + 1 < n => k += 2,
                    b'"' | b'\'' => {
                        quote = Some(b);
                        k += 1;
                    }
                    b'(' => {
                        paren_depth += 1;
                        k += 1;
                    }
                    b')' => {
                        paren_depth -= 1;
                        if paren_depth == 0 {
                            let full = line[dest_start..k].trim();
                            let dest = strip_markdown_title(full);
                            return Some((label, dest.to_string(), k + 1));
                        }
                        k += 1;
                    }
                    _ => k += next_char_len(line, k),
                }
            }
        }
        None
    }
}

/// Strips optional trailing Markdown link title (`"..."`, `'...'`, `(...)`) separated by whitespace,
/// while preserving unencoded spaces inside relative file paths when no title is present.
fn strip_markdown_title(full: &str) -> &str {
    let bytes = full.as_bytes();
    for (idx, &b) in bytes.iter().enumerate() {
        if b.is_ascii_whitespace() {
            let rest = full[idx..].trim_start();
            if rest.starts_with('"') || rest.starts_with('\'') || rest.starts_with('(') {
                return full[..idx].trim_end();
            }
        }
    }
    full
}

fn links_in_line(line: &str, lnum: usize, out: &mut Vec<ParsedLink>) {
    let spans = code_spans(line);
    let bytes = line.as_bytes();
    let n = bytes.len();
    let mut i = 0;

    while i < n {
        if in_spans(&spans, i) {
            i += 1;
            continue;
        }
        if bytes[i] == b'\\' {
            i += 1;
            if i < n {
                i += next_char_len(line, i);
            }
            continue;
        }

        if bytes[i] == b'!' && i + 2 < n && bytes[i + 1] == b'[' && bytes[i + 2] == b'[' {
            if let Some(close_rel) = line[i + 3..].find("]]") {
                let inner = &line[i + 3..i + 3 + close_rel];
                let raw_target = inner.split('|').next().unwrap_or("");
                let (target, heading, block) = split_target(raw_target);
                out.push(ParsedLink {
                    line: lnum,
                    syntax: LinkSyntax::Wikilink,
                    embed: true,
                    target,
                    heading,
                    block,
                });
                i = i + 3 + close_rel + 2;
                continue;
            }
        } else if bytes[i] == b'[' && i + 1 < n && bytes[i + 1] == b'[' {
            if let Some(close_rel) = line[i + 2..].find("]]") {
                let inner = &line[i + 2..i + 2 + close_rel];
                let raw_target = inner.split('|').next().unwrap_or("");
                let (target, heading, block) = split_target(raw_target);
                out.push(ParsedLink {
                    line: lnum,
                    syntax: LinkSyntax::Wikilink,
                    embed: false,
                    target,
                    heading,
                    block,
                });
                i = i + 2 + close_rel + 2;
                continue;
            }
        } else if bytes[i] == b'!' && i + 1 < n && bytes[i + 1] == b'[' {
            if let Some((label, dest, next_i)) = parse_markdown_link_at(line, i + 1, &spans) {
                if !dest.trim().is_empty() && !is_external_dest(&dest) {
                    let (target, heading, block) = split_target(&dest);
                    out.push(ParsedLink {
                        line: lnum,
                        syntax: LinkSyntax::Markdown,
                        embed: true,
                        target,
                        heading,
                        block,
                    });
                }
                if label.contains('[') {
                    links_in_line(label, lnum, out);
                }
                i = next_i;
                continue;
            }
        } else if bytes[i] == b'['
            && let Some((label, dest, next_i)) = parse_markdown_link_at(line, i, &spans)
        {
            if !dest.trim().is_empty() && !is_external_dest(&dest) {
                let (target, heading, block) = split_target(&dest);
                out.push(ParsedLink {
                    line: lnum,
                    syntax: LinkSyntax::Markdown,
                    embed: false,
                    target,
                    heading,
                    block,
                });
            }
            if label.contains('[') {
                links_in_line(label, lnum, out);
            }
            i = next_i;
            continue;
        }

        i += next_char_len(line, i);
    }
}

fn masked_for_tags(line: &str) -> Vec<bool> {
    let bytes = line.as_bytes();
    let n = bytes.len();
    let mut skip = vec![false; n];
    let mut i = 0;

    while i < n {
        if bytes[i] == b'`' {
            let ticks = count_byte_run(bytes, i, b'`');
            if let Some(end) = find_closing_backticks(bytes, i + ticks, ticks) {
                skip[i..end].fill(true);
                i = end;
            } else {
                skip[i..n].fill(true);
                break;
            }
        } else if bytes[i] == b'[' && i + 1 < n && bytes[i + 1] == b'[' {
            if let Some(close_rel) = line[i + 2..].find("]]") {
                let end = i + 2 + close_rel + 2;
                skip[i..end].fill(true);
                i = end;
            } else {
                skip[i..n].fill(true);
                break;
            }
        } else if bytes[i] == b'<' {
            if let Some(close_rel) = line[i + 1..].find('>') {
                let inner = &line[i + 1..i + 1 + close_rel];
                if inner.starts_with("http://")
                    || inner.starts_with("https://")
                    || is_angle_email(inner)
                {
                    let end = i + 1 + close_rel + 1;
                    skip[i..end].fill(true);
                    i = end;
                    continue;
                }
            }
            i += 1;
        } else if line[i..].starts_with("http://") || line[i..].starts_with("https://") {
            let end = line[i..]
                .find(char::is_whitespace)
                .map_or(n, |rel| i + rel);
            skip[i..end].fill(true);
            i = end;
        } else if bytes[i] == b'[' || (bytes[i] == b'!' && i + 1 < n && bytes[i + 1] == b'[') {
            let cursor = if bytes[i] == b'!' { i + 1 } else { i };
            if let Some(dest_rel) = line[cursor..].find("](") {
                let dest = cursor + dest_rel;
                let mut depth = 1usize;
                let mut k = dest + 2;
                while k < n && depth > 0 {
                    match bytes[k] {
                        b'(' => depth += 1,
                        b')' => depth -= 1,
                        _ => {}
                    }
                    k += 1;
                }
                if depth == 0 {
                    skip[dest..k].fill(true);
                    i = k;
                    continue;
                }
            }
            i += 1;
        } else {
            i += next_char_len(line, i);
        }
    }

    skip
}

fn is_angle_email(inner: &str) -> bool {
    let Some((local, domain)) = inner.split_once('@') else {
        return false;
    };
    !local.is_empty()
        && !domain.is_empty()
        && local
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'+' | b'_' | b'-'))
        && domain
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-'))
}

fn tags_in_line(line: &str) -> Vec<String> {
    let mut tags = Vec::new();
    let skip = masked_for_tags(line);
    let bytes = line.as_bytes();
    let n = bytes.len();
    let mut i = 0;

    while i < n {
        if bytes[i] == b'#' && !skip[i] {
            let prev_char = line[..i].chars().next_back();
            let prev_ok = prev_char
                .is_none_or(|c| c != '#' && !c.is_alphanumeric() && c != '_');
            if prev_ok {
                let start = i + 1;
                let mut end = start;
                for ch in line[start..].chars() {
                    if ch.is_alphanumeric() || matches!(ch, '_' | '-' | '/') {
                        end += ch.len_utf8();
                    } else {
                        break;
                    }
                }
                if end > start {
                    if let Some(tag) = clean_tag(&line[start..end]) {
                        tags.push(tag);
                    }
                    i = end;
                    continue;
                }
            }
            i += 1;
        } else {
            i += next_char_len(line, i);
        }
    }

    tags
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_frontmatter_title_aliases_tags_and_ignores_masked_regions() {
        let md = "\u{feff}---\r\ntitle: \"Budget: yearly\"\r\naliases:\r\n  - yearly plan\r\n  - \"Q4, Plan\"\r\ntags: [work, home]\r\n---\r\n\r\n# Ignored heading\r\n\r\nSee [[Other|UniqueLabel]] and [[Note#Section]] and ![[Embed#^blk]].\r\n[see](file.md#section) and #public\r\n`#hidden` and #shown\r\n\r\n```lua\r\n#secret\r\n[[fenced]]\r\n# Fenced heading\r\n```\r\n\r\n<div>#jsxTag</div>\r\n";

        let parsed = parse_markdown(md, "plan");
        assert_eq!(parsed.title, "Budget: yearly");
        assert_eq!(parsed.aliases, vec!["yearly plan", "Q4, Plan"]);
        assert_eq!(parsed.tags, vec!["work", "home", "public", "shown", "jsxTag"]);
        assert_eq!(
            parsed.headings,
            vec![Heading {
                level: 1,
                text: "Ignored heading".to_string(),
                line: 9,
            }]
        );
        assert_eq!(
            parsed.links,
            vec![
                ParsedLink {
                    line: 11,
                    syntax: LinkSyntax::Wikilink,
                    embed: false,
                    target: "Other".to_string(),
                    heading: None,
                    block: None,
                },
                ParsedLink {
                    line: 11,
                    syntax: LinkSyntax::Wikilink,
                    embed: false,
                    target: "Note".to_string(),
                    heading: Some("Section".to_string()),
                    block: None,
                },
                ParsedLink {
                    line: 11,
                    syntax: LinkSyntax::Wikilink,
                    embed: true,
                    target: "Embed".to_string(),
                    heading: None,
                    block: Some("blk".to_string()),
                },
                ParsedLink {
                    line: 12,
                    syntax: LinkSyntax::Markdown,
                    embed: false,
                    target: "file.md".to_string(),
                    heading: Some("section".to_string()),
                    block: None,
                },
            ]
        );
    }

    #[test]
    fn title_precedence_falls_back_from_non_string_frontmatter_to_heading_and_stem() {
        let numeric = parse_markdown("---\ntitle: 12\n---\n# Real Heading ^blk-1 ##\n", "n");
        assert_eq!(numeric.title, "Real Heading");
        assert_eq!(numeric.headings[0].text, "Real Heading");
        assert_eq!(numeric.headings[0].level, 1);

        let heading_only = parse_markdown("## Café notes\n\n#later\n", "cafe");
        assert_eq!(heading_only.title, "Café notes");
        assert_eq!(heading_only.tags, vec!["later"]);

        let stem_only = parse_markdown("just body text\n", "my-stem");
        assert_eq!(stem_only.title, "my-stem");
    }

    #[test]
    fn parses_scalar_and_block_frontmatter_variants() {
        let md = "---\nalias: Primary Alias\ntags: #alpha, beta gamma/sub-\n---\nBody #ALPHA\n";
        let parsed = parse_markdown(md, "note");
        assert_eq!(parsed.aliases, vec!["Primary Alias"]);
        assert_eq!(parsed.tags, vec!["alpha", "beta", "gamma/sub"]);

        let md_block = "---\ntags:\n  - dev/rust\n  - \"#TUI\"\naliases: [One, one, Two]\n---\n";
        let parsed_block = parse_markdown(md_block, "note");
        assert_eq!(parsed_block.tags, vec!["dev/rust", "TUI"]);
        assert_eq!(parsed_block.aliases, vec!["One", "Two"]);
    }

    #[test]
    fn skips_external_markdown_links_and_percent_decodes_local_paths() {
        let md = "[ext](https://example.com/a#frag) [mail](mailto:a@b.com) ![img](assets/my%20pic.png) [doc](<dir/My Note.md#Top> \"Title\") [p](sub/a%20b.md \"t\")\nhttps://example.com/#not-a-tag <https://foo.bar/#nope>\n";
        let parsed = parse_markdown(md, "links");
        assert!(parsed.tags.is_empty());
        assert_eq!(
            parsed.links,
            vec![
                ParsedLink {
                    line: 1,
                    syntax: LinkSyntax::Markdown,
                    embed: true,
                    target: "assets/my pic.png".to_string(),
                    heading: None,
                    block: None,
                },
                ParsedLink {
                    line: 1,
                    syntax: LinkSyntax::Markdown,
                    embed: false,
                    target: "dir/My Note.md".to_string(),
                    heading: Some("Top".to_string()),
                    block: None,
                },
                ParsedLink {
                    line: 1,
                    syntax: LinkSyntax::Markdown,
                    embed: false,
                    target: "sub/a b.md".to_string(),
                    heading: None,
                    block: None,
                },
            ]
        );
    }

    #[test]
    fn handles_tilde_fences_and_inline_code_masking() {
        let md = "~~~md\n[[inside-tilde]]\n#tilde-tag\n~~~\n``[[inside-double-ticks]] `#x` `` and `[[single]]` and [[Outside]]\n";
        let parsed = parse_markdown(md, "fences");
        assert!(parsed.tags.is_empty());
        assert_eq!(parsed.links.len(), 1);
        assert_eq!(parsed.links[0].target, "Outside");
        assert_eq!(parsed.links[0].line, 5);
    }
}
