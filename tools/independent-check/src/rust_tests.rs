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
    pub body: String,
    pub raw: String,
    pub ignored: bool,
}

/// `text` with every comment, string and character literal replaced by spaces of the same length.
pub fn mask(text: &str) -> Vec<u8> {
    let b = text.as_bytes();
    let mut out = b.to_vec();
    let blank = |out: &mut Vec<u8>, from: usize, to: usize| {
        for c in out.iter_mut().take(to).skip(from) {
            if *c != b'\n' {
                *c = b' ';
            }
        }
    };
    let mut i = 0;
    while i < b.len() {
        let start = i;
        if b[i..].starts_with(b"//") {
            while i < b.len() && b[i] != b'\n' {
                i += 1;
            }
            blank(&mut out, start, i);
        } else if b[i..].starts_with(b"/*") {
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
            i = i.min(b.len());
            blank(&mut out, start, i);
        } else if let Some(end) = raw_string_end(b, i) {
            i = end;
            blank(&mut out, start, i);
        } else if b[i] == b'"' {
            i += 1;
            while i < b.len() && b[i] != b'"' {
                i += if b[i] == b'\\' { 2 } else { 1 };
            }
            i = (i + 1).min(b.len());
            blank(&mut out, start, i);
        } else if b[i] == b'\'' {
            i = char_end(text, i);
            if i > start + 1 {
                blank(&mut out, start, i);
            }
        } else {
            i += 1;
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

fn is_test_module_attr(a: &str) -> bool {
    a.starts_with("#[cfg(") && !a.contains("not(test") && {
        let b = a.as_bytes();
        a.match_indices("test")
            .any(|(i, _)| !is_ident(b[i - 1]) && b.get(i + 4).is_none_or(|c| !is_ident(*c)))
    }
}

/// Byte ranges of `#[cfg(test)]` items, outermost only.
pub fn test_regions(text: &str) -> Vec<(usize, usize)> {
    let m = mask(text);
    let mut out = Vec::new();
    let mut i = 0;
    while i < m.len() {
        match attribute(&m, i) {
            Some((a, _)) if is_test_module_attr(&a) => {
                let end = item_end(&m, i);
                out.push((i, end));
                i = end;
            }
            Some((_, end)) => i = end,
            None => i += 1,
        }
    }
    out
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
        let mut key = name.clone();
        let mut n = 2;
        while out.contains_key(&key) {
            key = format!("{name}#{n}");
            n += 1;
        }
        out.insert(
            key,
            TestFn {
                body: squeeze(&text[start..end]),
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
    let regions = if whole {
        vec![(0, text.len())]
    } else {
        test_regions(text)
    };
    let mut out = String::new();
    for (a, b) in regions {
        out.push_str(&without_tests(&text[a..b]));
        out.push('\n');
    }
    squeeze(&out)
}

fn without_tests(text: &str) -> String {
    let m = mask(text);
    let (mut out, mut i, mut kept) = (String::new(), 0, 0);
    while i < m.len() {
        let (start, mut test, mut j) = (i, false, i);
        while let Some((a, end)) = attribute(&m, j) {
            test |= is_test_attr(&a);
            j = end;
            while j < m.len() && m[j].is_ascii_whitespace() {
                j += 1;
            }
        }
        if j == i {
            i += 1;
        } else if test {
            // Doc comments above the attributes stay behind: they are words, not behaviour.
            out.push_str(&text[kept..start]);
            i = item_end(&m, j);
            kept = i;
        } else {
            i = j;
        }
    }
    out.push_str(&text[kept..]);
    // Compare behaviour: drop comments, keep string literals.
    strip_comments(&out)
}

fn strip_comments(text: &str) -> String {
    text.lines()
        .map(|l| {
            if l.trim_start().starts_with("//") {
                ""
            } else {
                l
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn squeeze(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The old file with its test regions replaced by those of the new file, so that new in-file
/// tests can run on old code. `None` when the regions do not pair up.
pub fn transplant(old: &str, new: &str) -> Option<String> {
    let (o, n) = (test_regions(old), test_regions(new));
    if n.is_empty() || (o.len() != n.len() && !o.is_empty()) {
        return None;
    }
    if o.is_empty() {
        let added: Vec<&str> = n.iter().map(|(a, b)| &new[*a..*b]).collect();
        return Some(format!("{old}\n{}\n", added.join("\n")));
    }
    let (mut out, mut at) = (String::new(), 0);
    for ((oa, ob), (na, nb)) in o.iter().zip(&n) {
        out.push_str(&old[at..*oa]);
        out.push_str(&new[*na..*nb]);
        at = *ob;
    }
    out.push_str(&old[at..]);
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
    fn cfg_attributes_that_name_test_are_told_apart() {
        assert!(is_test_module_attr("#[cfg(test)]"));
        assert!(is_test_module_attr("#[cfg(all(test,unix))]"));
        assert!(!is_test_module_attr("#[cfg(not(test))]"));
        assert!(!is_test_module_attr("#[cfg(feature=\"latest\")]"));
        assert!(is_test_attr("#[tokio::test(flavor)]") && !is_test_attr("#[testing]"));
    }

    #[test]
    fn transplant_keeps_old_code_and_takes_new_tests() {
        let new = SRC.replace("'}' }", "'x' }").replace("13", "17");
        let t = transplant(SRC, &new).unwrap();
        assert!(t.contains("'}' }") && t.contains("17") && t.contains("fn after"));
    }
}
