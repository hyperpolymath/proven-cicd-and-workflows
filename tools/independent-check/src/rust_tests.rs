// SPDX-License-Identifier: MPL-2.0
//! Finds the test code inside a Rust source file, without a full parser.
//!
//! Tests often live in the file they test, so a changed expectation can hide in a file that no
//! path rule calls a test. The scanner masks comments, strings and character literals, so that a
//! brace or a `#[test]` inside a string cannot move a boundary.

use std::collections::BTreeMap;

/// One test function: its text with whitespace collapsed, its text as written, and whether it is ignored.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TestFn {
    /// Path inside the file, such as `tests::name`.
    pub path: String,
    /// The comment lines straight above it.
    pub above: String,
    pub body: String,
    pub raw: String,
    pub ignored: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Kind {
    Code,
    Comment,
    Literal,
}

/// The end of the block comment at `i`. Block comments nest.
fn block_comment_end(b: &[u8], mut i: usize) -> usize {
    let mut depth = 0usize;
    while i < b.len() {
        if b[i..].starts_with(b"/*") {
            depth += 1;
            i += 2;
        } else if b[i..].starts_with(b"*/") {
            depth -= 1;
            i += 2;
            if depth == 0 {
                break;
            }
        } else {
            i += 1;
        }
    }
    i.min(b.len())
}

fn string_end(b: &[u8], mut i: usize) -> usize {
    i += 1;
    while i < b.len() && b[i] != b'"' {
        i += if b[i] == b'\\' { 2 } else { 1 };
    }
    (i + 1).min(b.len())
}

/// The comment or literal that starts at `i`, if one does, and its end.
fn piece_at(text: &str, i: usize) -> Option<(Kind, usize)> {
    let b = text.as_bytes();
    if b[i..].starts_with(b"//") {
        let len = b[i..].iter().take_while(|c| **c != b'\n').count();
        return Some((Kind::Comment, i + len));
    }
    if b[i..].starts_with(b"/*") {
        return Some((Kind::Comment, block_comment_end(b, i)));
    }
    if let Some(end) = raw_string_end(b, i) {
        return Some((Kind::Literal, end));
    }
    match b[i] {
        b'"' => Some((Kind::Literal, string_end(b, i))),
        b'\'' => Some(char_end(text, i))
            .filter(|end| *end > i + 1)
            .map(|end| (Kind::Literal, end)),
        _ => None,
    }
}

/// The whole text cut into code, comments and literals, in order.
fn pieces(text: &str) -> Vec<(Kind, usize, usize)> {
    let (mut out, mut i, mut code) = (Vec::new(), 0, 0);
    while i < text.len() {
        let Some((kind, end)) = piece_at(text, i) else {
            i += 1;
            continue;
        };
        if code < i {
            out.push((Kind::Code, code, i));
        }
        out.push((kind, i, end));
        i = end;
        code = end;
    }
    if code < text.len() {
        out.push((Kind::Code, code, text.len()));
    }
    out
}

/// `text` with every comment, string and character literal replaced by spaces of the same length.
pub fn mask(text: &str) -> Vec<u8> {
    let mut out = text.as_bytes().to_vec();
    for (_, a, b) in pieces(text).iter().filter(|p| p.0 != Kind::Code) {
        for c in out[*a..*b].iter_mut().filter(|c| **c != b'\n') {
            *c = b' ';
        }
    }
    out
}

/// `text` with each run of whitespace made one space, but never inside a literal: `"a  b"` and
/// `"a b"` are different expectations.
fn squeeze(text: &str, comments: bool) -> String {
    let mut out = String::new();
    let mut gap = false;
    for (kind, a, b) in pieces(text) {
        if kind == Kind::Literal {
            if gap && !out.is_empty() {
                out.push(' ');
            }
            out.push_str(&text[a..b]);
            gap = false;
            continue;
        }
        if kind == Kind::Comment && !comments {
            gap = true;
            continue;
        }
        for c in text[a..b].chars() {
            if c.is_whitespace() {
                gap = true;
                continue;
            }
            if gap && !out.is_empty() {
                out.push(' ');
            }
            gap = false;
            out.push(c);
        }
    }
    out
}

/// Is a fenced block with these labels run as a test? Any other label, such as `text`, makes it words.
fn runs_as_rust(labels: &str) -> bool {
    let known = [
        "rust",
        "ignore",
        "no_run",
        "should_panic",
        "compile_fail",
        "test_harness",
        "standalone_crate",
    ];
    let mut all = labels
        .split([',', ' ', '\t'])
        .filter(|l| !l.is_empty())
        .peekable();
    labels.split([',', ' ', '\t']).any(|l| l == "rust")
        || all.all(|l| {
            known.contains(&l)
                || ["edition", "ignore-", "E0"]
                    .iter()
                    .any(|k| l.starts_with(k))
        })
}

/// The code in doc comments, which `cargo test` runs: fenced blocks with their labels (`ignore`,
/// `should_panic`), and lines indented by four spaces that do not go on with a sentence. The
/// blanks stay, because they count in a literal over more than one line.
pub fn doc_tests(text: &str) -> String {
    let mut out = String::new();
    // In a fenced block: is it a test? And could an indented line start code here?
    let (mut fence, mut fresh) = (None, true);
    let mut end = 0;
    for (_, a, b) in pieces(text).iter().filter(|p| p.0 == Kind::Comment) {
        let c = &text[*a..*b];
        let line = (c.starts_with("///") && !c.starts_with("////")) || c.starts_with("//!");
        let block = (c.starts_with("/**") && !c.starts_with("/***")) || c.starts_with("/*!");
        if !line && !block {
            continue;
        }
        // Code between two comments ends the first one.
        if !text[end..*a].trim().is_empty() {
            (fence, fresh) = (None, true);
        }
        end = *b;
        for l in c[3..].trim_end().trim_end_matches("*/").split('\n') {
            let words = l.trim_start().trim_start_matches("* ").trim();
            let mark = words.strip_prefix("```").or(words.strip_prefix("~~~"));
            let keep = match (mark, fence) {
                (Some(labels), None) => {
                    let test = runs_as_rust(labels);
                    fence = Some(test);
                    test
                }
                (Some(_), Some(test)) => {
                    fence = None;
                    test
                }
                (None, Some(test)) => test,
                (None, None) => fresh && l.starts_with("     ") && !words.is_empty(),
            };
            fresh = fence.is_none() && (words.is_empty() || words == "*" || mark.is_some() || keep);
            if keep {
                // As it stands: a blank can be inside a literal.
                out.push_str(l);
                out.push('\n');
            }
        }
    }
    out
}

/// The function whose body or signature holds byte `at`, the innermost one, as a byte range.
pub fn function_at(text: &str, at: usize) -> Option<(usize, usize)> {
    let m = mask(text);
    let mut found = None;
    for (i, _) in text.match_indices("fn ").filter(|x| x.0 <= at) {
        // Not in a comment or a string, and not the end of another word.
        if !m[i..].starts_with(b"fn ") || (i > 0 && is_ident(m[i - 1])) {
            continue;
        }
        let end = item_end(&m, i);
        if at < end {
            found = Some((i, end));
        }
    }
    found
}

/// Byte ranges of the arguments of `stringify!`, which turns its own layout into text.
fn stringified(m: &[u8]) -> Vec<(usize, usize)> {
    const NAME: &[u8] = b"stringify!";
    let mut out = Vec::new();
    for i in (0..m.len()).filter(|i| m[*i..].starts_with(NAME)) {
        let mut depth = 0i64;
        for (n, c) in m[i + NAME.len()..].iter().enumerate() {
            match c {
                b'(' | b'[' | b'{' => depth += 1,
                b')' | b']' | b'}' => depth -= 1,
                _ => {}
            }
            if depth == 0 && !c.is_ascii_whitespace() {
                out.push((i, i + NAME.len() + n));
                break;
            }
        }
    }
    out
}

/// Would `a` and `b` read as something else without the space between them, as in `a b` or `> >`?
fn needs_space(a: char, b: char) -> bool {
    let word = |c: char| c.is_alphanumeric() || c == '_' || c == '"' || c == '\'';
    let sign = |c: char| "=<>&|+-*/%^!.:".contains(c);
    word(a) && word(b) || sign(a) && sign(b)
}

/// What the compiler sees: no comments, and no layout. A space stays where taking it out would join
/// two tokens, and in `stringify!`.
pub fn essence(text: &str) -> String {
    let kept = stringified(&mask(text));
    let mut out = String::new();
    let mut gap = false;
    for (kind, a, b) in pieces(text) {
        if kind == Kind::Comment {
            gap = true;
            continue;
        }
        for (n, c) in text[a..b].char_indices() {
            if kind == Kind::Code && c.is_whitespace() {
                gap = true;
                continue;
            }
            let at = a + n;
            if gap
                && out.chars().next_back().is_some_and(|last| {
                    needs_space(last, c) || kept.iter().any(|(x, y)| *x < at && at < *y)
                })
            {
                out.push(' ');
            }
            gap = false;
            out.push(c);
        }
    }
    out
}

/// The inline modules around byte `at`, such as `tests::deep`.
fn module_path(m: &[u8], at: usize) -> String {
    let (mut out, mut i) = (Vec::new(), 0);
    while i < at {
        if !m[i..].starts_with(b"mod ") || (i > 0 && is_ident(m[i - 1])) {
            i += 1;
            continue;
        }
        let name: String = m[i + 4..]
            .iter()
            .skip_while(|c| c.is_ascii_whitespace())
            .take_while(|c| is_ident(**c))
            .map(|c| *c as char)
            .collect();
        let end = item_end(m, i);
        if end > at {
            out.push(name);
            i += 4;
        } else {
            i = end.max(i + 1);
        }
    }
    out.join("::")
}

/// The modules that `#[path = "..."] mod name;` takes from a file of any name: the path as written,
/// and the module inside this file.
pub fn path_modules(text: &str) -> Vec<(String, String)> {
    let m = mask(text);
    let (mut out, mut i) = (Vec::new(), 0);
    while i < m.len() {
        let (start, mut path, mut j) = (i, None, i);
        while let Some((a, end)) = attribute(&m, j) {
            if a.starts_with("#[path=") {
                path = text[j..end].split('"').nth(1);
            }
            j = end;
            while j < m.len() && m[j].is_ascii_whitespace() {
                j += 1;
            }
        }
        i = if j == start { i + 1 } else { j };
        let Some(path) = path else {
            continue;
        };
        let item = String::from_utf8_lossy(&m[j..item_end(&m, j)]).into_owned();
        let mut words = item.trim_end_matches(';').split_whitespace();
        if let Some(name) = words.find(|w| *w == "mod").and_then(|_| words.next()) {
            let above = module_path(&m, start);
            let name = name.trim_start_matches("r#");
            let module = if above.is_empty() {
                name.to_string()
            } else {
                format!("{above}::{name}")
            };
            out.push((path.to_string(), module));
        }
    }
    out
}

fn is_ident(c: u8) -> bool {
    c.is_ascii_alphanumeric() || c == b'_' || c >= 0x80
}

fn raw_string_end(b: &[u8], i: usize) -> Option<usize> {
    if i > 0 && is_ident(b[i - 1]) {
        return None;
    }
    let mut j = i;
    if j < b.len() && (b[j] == b'b' || b[j] == b'c') {
        j += 1;
    }
    if b.get(j) != Some(&b'r') {
        return None;
    }
    j += 1;
    let hashes = b[j..].iter().take_while(|c| **c == b'#').count();
    j += hashes;
    if b.get(j) != Some(&b'"') {
        return None;
    }
    j += 1;
    while j < b.len() {
        if b[j] == b'"' && b[j + 1..].iter().take_while(|c| **c == b'#').count() >= hashes {
            return Some(j + 1 + hashes);
        }
        j += 1;
    }
    Some(b.len())
}

/// The end of a character literal at `i`, or `i + 1` when the quote starts a lifetime.
fn char_end(text: &str, i: usize) -> usize {
    let rest = &text[i + 1..];
    let mut chars = rest.char_indices();
    match chars.next() {
        Some((_, '\\')) => match rest[1..].char_indices().skip(1).find(|(_, c)| *c == '\'') {
            Some((n, _)) => i + 1 + 1 + n + 1,
            None => i + 1,
        },
        Some((_, c)) if rest[c.len_utf8()..].starts_with('\'') => i + 1 + c.len_utf8() + 1,
        _ => i + 1,
    }
}

/// The end of the item whose attribute starts at `from`: its closing brace, or its semicolon.
fn item_end(m: &[u8], from: usize) -> usize {
    let (mut depth, mut nested, mut i) = (0i64, 0i64, from);
    while i < m.len() {
        match m[i] {
            b'(' | b'[' => nested += 1,
            b')' | b']' => nested -= 1,
            b'{' => depth += 1,
            b'}' => {
                depth -= 1;
                if depth <= 0 {
                    return i + 1;
                }
            }
            b';' if depth == 0 && nested == 0 => return i + 1,
            _ => {}
        }
        i += 1;
    }
    m.len()
}

/// The attribute at `i` (`#[...]`) as text without spaces, and its end.
fn attribute(m: &[u8], i: usize) -> Option<(String, usize)> {
    if !m[i..].starts_with(b"#[") {
        return None;
    }
    let mut depth = 0i64;
    for (n, c) in m[i + 1..].iter().enumerate() {
        match c {
            b'[' => depth += 1,
            b']' => depth -= 1,
            _ => {}
        }
        if depth == 0 {
            let end = i + 1 + n + 1;
            let s = String::from_utf8_lossy(&m[i..end])
                .split_whitespace()
                .collect();
            return Some((s, end));
        }
    }
    None
}

/// `#[test]`, `#[tokio::test]`, `#[rstest]`, and the like.
fn is_test_attr(a: &str) -> bool {
    let name = a
        .trim_start_matches("#[")
        .split(['(', ']', '='])
        .next()
        .unwrap_or("");
    let last = name.rsplit("::").next().unwrap_or("");
    last == "test" || last == "rstest" || last == "test_case"
}

/// `#[cfg(...)]` that names `test`: a test may rely on the item, also when other builds have it.
fn is_test_module_attr(a: &str) -> bool {
    a.starts_with("#[cfg(") && !a.contains("not(test") && {
        let b = a.as_bytes();
        a.match_indices("test")
            .any(|(i, _)| !is_ident(b[i - 1]) && b.get(i + 4).is_none_or(|c| !is_ident(*c)))
    }
}

/// Is `cfg` always `value` in a build without `test`, whatever else is set? `cfg` has no spaces.
fn settled(cfg: &str, value: bool) -> bool {
    if cfg == "test" {
        return !value;
    }
    let Some((name, args)) = cfg.strip_suffix(')').and_then(|c| c.split_once('(')) else {
        return false;
    };
    let (mut depth, mut from, mut parts) = (0i64, 0, Vec::new());
    for (i, c) in args.char_indices() {
        match c {
            '(' => depth += 1,
            ')' => depth -= 1,
            ',' if depth == 0 => {
                parts.push(&args[from..i]);
                from = i + 1;
            }
            _ => {}
        }
    }
    parts.push(&args[from..]);
    parts.retain(|p| !p.is_empty());
    let mut each = parts.iter().map(|p| settled(p, value != (name == "not")));
    match name {
        "not" => parts.len() == 1 && each.all(|x| x),
        // One false part settles `all` as false; one true part settles `any` as true.
        "all" if !value => each.any(|x| x),
        "any" if value => each.any(|x| x),
        "all" | "any" => each.all(|x| x),
        _ => false,
    }
}

/// `#[cfg(...)]` that no build without `test` has. `any(test, unix)` is not one: that code is used.
fn is_test_only_attr(a: &str) -> bool {
    a.strip_prefix("#[cfg(")
        .and_then(|x| x.strip_suffix(")]"))
        .is_some_and(|x| settled(x.trim_end_matches(','), false))
}

/// Byte ranges of the items that only a test build has, outermost only.
pub fn test_regions(text: &str) -> Vec<(usize, usize)> {
    regions(text, is_test_only_attr)
}

/// Byte ranges of the items that have an attribute that is `wanted`, outermost only, from the
/// first attribute of the item.
fn regions(text: &str, wanted: fn(&str) -> bool) -> Vec<(usize, usize)> {
    let m = mask(text);
    let (mut out, mut i) = (Vec::new(), 0);
    while i < m.len() {
        let (start, mut found, mut j) = (i, false, i);
        while let Some((a, end)) = attribute(&m, j) {
            found |= wanted(&a);
            j = end;
            while j < m.len() && m[j].is_ascii_whitespace() {
                j += 1;
            }
        }
        i = match (j == start, found) {
            (true, _) => i + 1,
            (_, true) => item_end(&m, j),
            _ => j,
        };
        if found {
            out.push((start, i));
        }
    }
    out
}

fn comments_above(before: &str) -> String {
    before
        .lines()
        .rev()
        .skip_while(|l| l.trim().is_empty())
        .take_while(|l| l.trim_start().starts_with("//"))
        .collect::<Vec<_>>()
        .join(" ")
}

/// Every test function in the file by name. A name used twice gets `#2`, `#3`, ...
pub fn test_fns(text: &str) -> BTreeMap<String, TestFn> {
    let m = mask(text);
    let mut out = BTreeMap::new();
    let mut i = 0;
    while i < m.len() {
        let Some((_, _)) = attribute(&m, i) else {
            i += 1;
            continue;
        };
        // A run of attributes belongs to one item.
        let (start, mut test, mut ignored, mut j) = (i, false, false, i);
        while let Some((a, end)) = attribute(&m, j) {
            test |= is_test_attr(&a);
            ignored |=
                a.starts_with("#[ignore") || (a.starts_with("#[cfg_attr(") && a.contains("ignore"));
            j = end;
            while j < m.len() && m[j].is_ascii_whitespace() {
                j += 1;
            }
        }
        if !test {
            i = j;
            continue;
        }
        let end = item_end(&m, j);
        let sig = String::from_utf8_lossy(&m[j..end]).into_owned();
        let name = sig
            .split_once("fn ")
            .map(|(_, r)| {
                r.trim_start()
                    .chars()
                    .take_while(|c| c.is_alphanumeric() || *c == '_')
                    .collect::<String>()
            })
            .unwrap_or_default();
        let inside = module_path(&m, start);
        let path = if inside.is_empty() {
            name.clone()
        } else {
            format!("{inside}::{name}")
        };
        let mut key = name.clone();
        let mut n = 2;
        while out.contains_key(&key) {
            key = format!("{name}#{n}");
            n += 1;
        }
        out.insert(
            key,
            TestFn {
                path,
                above: comments_above(&text[..start]),
                body: squeeze(&text[start..end], true),
                raw: text[start..end].to_string(),
                ignored,
            },
        );
        i = end;
    }
    out
}

/// Test support: the test regions (or the whole file) with the test functions taken out.
pub fn support(text: &str, whole: bool) -> String {
    let found = if whole {
        vec![(0, text.len())]
    } else {
        regions(text, is_test_module_attr)
    };
    let mut out = String::new();
    for (a, b) in found {
        out.push_str(&without_tests(&text[a..b]));
        out.push('\n');
    }
    // Compare behaviour: a changed comment is not a changed helper.
    squeeze(&out, false)
}

/// Byte ranges of the test functions, attributes included. Doc comments above them stay out: they
/// are words, not behaviour.
fn test_fn_ranges(text: &str) -> Vec<(usize, usize)> {
    regions(text, is_test_attr)
}

/// Byte ranges of all test code: `#[cfg(test)]` items, and test functions wherever they are.
pub fn test_code(text: &str) -> Vec<(usize, usize)> {
    let mut out = test_regions(text);
    out.extend(test_fn_ranges(text));
    out
}

fn without_tests(text: &str) -> String {
    let (mut out, mut kept) = (String::new(), 0);
    for (a, b) in test_fn_ranges(text) {
        out.push_str(&text[kept..a]);
        kept = b;
    }
    out.push_str(&text[kept..]);
    out
}

/// The old file with its test code replaced by that of the new file, so that new in-file tests can
/// run on old code. `None` when the two do not pair up.
pub fn transplant(old: &str, new: &str) -> Option<String> {
    let (o, n) = (test_regions(old), test_regions(new));
    if n.is_empty() && o.is_empty() {
        return move_loose_tests(old, new);
    }
    if n.is_empty() || (o.len() != n.len() && !o.is_empty()) {
        return None;
    }
    if o.is_empty() {
        let added: Vec<&str> = n.iter().map(|(a, b)| &new[*a..*b]).collect();
        let out = format!("{old}\n{}\n", added.join("\n"));
        return move_loose_tests(&out, new).or(Some(out));
    }
    let (mut out, mut at) = (String::new(), 0);
    for ((oa, ob), (na, nb)) in o.iter().zip(&n) {
        out.push_str(&old[at..*oa]);
        out.push_str(&new[*na..*nb]);
        at = *ob;
    }
    out.push_str(&old[at..]);
    move_loose_tests(&out, new).or(Some(out))
}

/// A test function that is in no test-only item: its module, its name, and its place.
type Loose = (String, String, (usize, usize));

fn loose_tests(text: &str) -> Vec<Loose> {
    let (m, only) = (mask(text), test_regions(text));
    test_fn_ranges(text)
        .into_iter()
        .filter(|(a, _)| !only.iter().any(|r| r.0 <= *a && *a < r.1))
        .filter_map(|(a, b)| {
            let name = test_fns(&text[a..b]).into_keys().next()?;
            Some((module_path(&m, a), name, (a, b)))
        })
        .collect()
}

/// Where something can be added at the end of the inline module `path`.
fn module_end(text: &str, path: &str) -> Option<usize> {
    if path.is_empty() {
        return Some(text.len());
    }
    let m = mask(text);
    let (above, name) = path.rsplit_once("::").unwrap_or(("", path));
    let wanted = format!("mod {name}");
    (0..m.len())
        .filter(|i| m[*i..].starts_with(wanted.as_bytes()) && (*i == 0 || !is_ident(m[*i - 1])))
        .filter(|i| !m.get(i + wanted.len()).is_some_and(|c| is_ident(*c)))
        .find(|i| module_path(&m, *i) == above)
        .map(|i| item_end(&m, i))
        .filter(|end| m[end - 1] == b'}')
        .map(|end| end - 1)
}

/// `old` with the loose tests of `new` in place of its own, one function at a time: the code beside
/// them is not test code. `None` when there are none, or one has no clear place.
fn move_loose_tests(old: &str, new: &str) -> Option<String> {
    let (o, n) = (loose_tests(old), loose_tests(new));
    let twice = |l: &[Loose]| {
        (1..l.len()).any(|i| l[..i].iter().any(|x| (&x.0, &x.1) == (&l[i].0, &l[i].1)))
    };
    if (o.is_empty() && n.is_empty()) || twice(&o) || twice(&n) {
        return None;
    }
    // Place, end, and what comes there. A test that is gone leaves nothing.
    let mut edits: Vec<(usize, usize, String)> =
        o.iter().map(|x| (x.2 .0, x.2 .1, String::new())).collect();
    for (module, name, (a, b)) in &n {
        let text = &new[*a..*b];
        if let Some(i) = o.iter().position(|x| (&x.0, &x.1) == (module, name)) {
            edits[i].2 = text.to_string();
            continue;
        }
        let end = module_end(old, module)?;
        edits.push((end, end, format!("\n{text}\n")));
    }
    // Those for one place stay in order.
    edits.sort_by_key(|e| e.0);
    let mut out = old.to_string();
    for (a, b, text) in edits.iter().rev() {
        out.replace_range(*a..*b, text);
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    const SRC: &str = "fn f<'a>(x: &'a str) -> char { '}' }\n#[cfg(test)]\nmod tests {\n    const S: &str = \"} #[test] fn no() {}\";\n    fn helper() -> usize { 1 }\n    #[test]\n    fn one() { assert_eq!(helper(), 13); }\n    #[test]\n    #[ignore = \"slow\"]\n    fn two() {}\n}\nfn after() {}\n";

    #[test]
    fn literals_do_not_move_boundaries() {
        let r = test_regions(SRC);
        assert_eq!(r.len(), 1);
        assert!(SRC[r[0].0..r[0].1].ends_with("fn two() {}\n}"));
        let t = test_fns(SRC);
        assert_eq!(t.keys().collect::<Vec<_>>(), ["one", "two"]);
        assert!(t["two"].ignored && !t["one"].ignored);
    }

    #[test]
    fn a_changed_number_changes_only_its_own_test() {
        let new = SRC.replace("13", "17");
        let (a, b) = (test_fns(SRC), test_fns(&new));
        assert_ne!(a["one"], b["one"]);
        assert_eq!(a["two"], b["two"]);
        assert_eq!(support(SRC, false), support(&new, false));
    }

    #[test]
    fn a_changed_helper_is_seen() {
        let new = SRC.replace("usize { 1 }", "usize { 13 }");
        assert_ne!(support(SRC, false), support(&new, false));
        assert!(support(SRC, false).contains("fn helper"));
        assert!(!support(SRC, false).contains("assert_eq"));
    }

    #[test]
    fn escapes_raw_strings_and_nested_comments_are_masked() {
        let s = "let a = '\\''; let b = r#\"}\"{\"#; /* { /* } */ { */ let c = b'{'; \"\\\"}\"";
        let m = String::from_utf8(mask(s)).unwrap();
        assert!(!m.contains('{') && !m.contains('}'), "{m}");
        assert!(m.contains("let c ="));
    }

    #[test]
    fn spaces_count_inside_a_literal_and_nowhere_else() {
        let a = "#[test]\nfn t() { assert_eq!(f(), \"a b\"); }";
        let body = |s: &str| test_fns(s)["t"].body.clone();
        assert_ne!(body(a), body(&a.replace("a b", "a  b")));
        assert_eq!(body(a), body(&a.replace("{ assert", "{\n    assert")));
        let help = |s: &str| support(&format!("const S: &str = {s};"), true);
        assert_ne!(help("\"a b\""), help("\"a  b\""));
        assert_eq!(help("1"), help("/* why */ 1"));
        assert_eq!(essence("a (\"x y\") // z"), "a(\"x y\")");
    }

    #[test]
    fn layout_is_not_essence_but_a_token_boundary_is() {
        let same = |a: &str, b: &str| essence(a) == essence(b);
        assert!(same("a.b(c, d)", "a\n    .b( c,\n d ) // why"));
        assert!(same("if a { b }", "if a{b}"));
        assert!(same("stringify!(a) + b", "stringify!(a)+b"));
        assert!(!same("stringify!(a b)", "stringify!(ab)"));
        assert!(!same("stringify!(a + b)", "stringify!(a+b)"));
        assert!(!same("m!(a b)", "m!(ab)"));
        assert!(!same("m!(> >)", "m!(>>)"));
        assert!(!same("m!(b \"x\")", "m!(b\"x\")"));
        assert!(!same("m!(a/**/b)", "m!(ab)"));
    }

    #[test]
    fn a_test_function_outside_a_module_is_test_code() {
        let s = "fn f() {}\n#[test]\nfn t() {}\nfn g() {}\n";
        let r = test_code(s);
        assert_eq!(r.len(), 1);
        assert_eq!(&s[r[0].0..r[0].1], "#[test]\nfn t() {}");
    }

    #[test]
    fn a_test_module_starts_at_its_first_attribute() {
        let s = "fn f() {}\n#[allow(dead_code)]\n#[cfg(test)]\n#[rustfmt::skip]\nmod t {}\n#[inline]\nfn g() {}\n";
        let r = test_code(s);
        assert_eq!(r.len(), 1);
        assert!(s[r[0].0..].starts_with("#[allow") && s[..r[0].1].ends_with("mod t {}"));
    }

    #[test]
    fn only_code_that_no_other_build_has_is_test_only() {
        for a in [
            "test",
            "all(test,unix)",
            "all(unix,any(test))",
            "any(test,all(test,unix))",
            "not(not(test))",
            "not(any(not(test),unix))",
        ] {
            assert!(is_test_only_attr(&format!("#[cfg({a})]")), "{a}");
        }
        for a in [
            "any(test,unix)",
            "not(test)",
            "unix",
            "all(any(test,unix),windows)",
            "any(not(test),test)",
            "all()",
            "any()",
            "feature=",
        ] {
            // `any()` is never built at all, so nothing is lost by calling it test code.
            assert_eq!(
                is_test_only_attr(&format!("#[cfg({a})]")),
                a == "any()",
                "{a}"
            );
        }
    }

    #[test]
    fn code_in_doc_comments_is_a_test_and_the_words_are_not() {
        let s = "/// Words.\n/// ```\n/// assert!(x);\n/// ```\n/// More.\nfn f() {} // ```\n";
        assert_eq!(doc_tests(s), " ```\n assert!(x);\n ```\n");
        assert_eq!(doc_tests(&s.replace("Words", "Other")), doc_tests(s));
        assert_ne!(doc_tests(&s.replacen("```", "```ignore", 1)), doc_tests(s));
        assert_eq!(
            doc_tests("/** a\n * ```\n * g();\n * ```\n */"),
            " * ```\n * g();\n * ```\n"
        );
        assert_eq!(doc_tests("///     h();\n//// ```\n"), "     h();\n");
        // Not tests: another language, and the second line of a sentence.
        assert_eq!(doc_tests("/// ```text\n/// x\n/// ```\n"), "");
        assert_eq!(doc_tests("/// - a word\n///     and more\n"), "");
        assert_eq!(doc_tests("/// Words.\n///\n///     i();\n"), "     i();\n");
        assert_eq!(
            doc_tests("/// ```rust,ignore\n/// x\n/// ```\n"),
            " ```rust,ignore\n x\n ```\n"
        );
        // A block that was never closed ends with its comment.
        assert_eq!(
            doc_tests("/// ```text\nfn f() {}\n/// ```\n/// j();\n"),
            " ```\n j();\n"
        );
        // A blank can be inside a literal over two lines.
        let s = "/// ```\n/// f(r\"a\n/// b\");\n/// ```\n";
        assert_ne!(doc_tests(&s.replace("/// b", "///  b")), doc_tests(s));
    }

    #[test]
    fn the_innermost_function_is_found() {
        let s = "fn a() { fn b() { 1; } 2; } // fn c() {\nstruct S;";
        let at = |w: &str| function_at(s, s.find(w).unwrap()).map(|r| &s[r.0..r.1]);
        assert_eq!(at("1"), Some("fn b() { 1; }"));
        assert!(at("2").unwrap().starts_with("fn a()"));
        assert_eq!(at("struct"), None);
    }

    #[test]
    fn a_test_has_a_path_inside_its_file() {
        let s = "mod a { fn x() {} }\nmod b { mod c { #[test] fn t() {} } }\n#[test]\nfn u() {}";
        let t = test_fns(s);
        assert_eq!(
            (t["t"].path.as_str(), t["u"].path.as_str()),
            ("b::c::t", "u")
        );
    }

    #[test]
    fn cfg_attributes_that_name_test_are_told_apart() {
        assert!(is_test_module_attr("#[cfg(test)]"));
        assert!(is_test_module_attr("#[cfg(all(test,unix))]"));
        assert!(!is_test_module_attr("#[cfg(not(test))]"));
        assert!(!is_test_module_attr("#[cfg(feature=\"latest\")]"));
        assert!(is_test_attr("#[tokio::test(flavor)]") && !is_test_attr("#[testing]"));
    }

    #[test]
    fn a_module_can_name_its_file() {
        let s = "#[cfg(test)]\n#[path = \"checks.rs\"]\nmod regression;\nmod a {\n    #[path = \"b/c.rs\"]\n    pub(crate) mod d;\n}\n// #[path = \"no.rs\"] mod no;\nmod plain;\n";
        let two = |a: &str, b: &str| (a.to_string(), b.to_string());
        assert_eq!(
            path_modules(s),
            [two("checks.rs", "regression"), two("b/c.rs", "a::d")]
        );
    }

    #[test]
    fn a_test_beside_other_code_moves_alone() {
        let old = "#[cfg(any(test, unix))]\nmod a {\n    fn f() -> u8 { 1 }\n    #[test]\n    fn t() { f(); }\n}\nfn z() {}\n";
        let new = old.replace("1 }", "2 }").replace(
            "fn t() { f(); }",
            "fn t() { assert_eq!(f(), 2); }\n    #[test]\n    fn u() {}\n    #[test]\n    fn v() {}",
        );
        let t = transplant(old, &new).unwrap();
        assert!(t.contains("fn f() -> u8 { 1 }") && t.contains("assert_eq!(f(), 2)"));
        let paths: Vec<String> = test_fns(&t).into_values().map(|x| x.path).collect();
        assert_eq!(paths, ["a::t", "a::u", "a::v"]);
        assert_eq!(transplant(&new, old).map(|t| test_fns(&t).len()), Some(1));
        assert_eq!(transplant("fn z() {}", &new), None);
        assert_eq!(transplant("fn z() {}", "fn z() { 1; }"), None);
    }

    #[test]
    fn transplant_keeps_old_code_and_takes_new_tests() {
        let new = SRC.replace("'}' }", "'x' }").replace("13", "17");
        let t = transplant(SRC, &new).unwrap();
        assert!(t.contains("'}' }") && t.contains("17") && t.contains("fn after"));
    }
}
