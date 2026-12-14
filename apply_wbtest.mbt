// 白盒测试：patch 应用、反向补丁与序列化。
//
// 这里优先用 assert_eq 而不是快照：apply 的正确性是「新文本等于什么」
// 这种硬结论，固化成快照反而容易把当下的错误行为当成期望值。
//
// 逐行拼文本用本地的 `text`，避免和 diff_parser_wbtest 的 `src` 重名。

///|
fn text(lines : Array[String]) -> String {
  lines.join("\n")
}

///|
fn p(diff_text : String) -> Diff raise ApplyError {
  parse_diff(diff_text) catch {
    BadDiff(no, msg) => raise ApplyConflict("<test>", "<test>", no, msg, None)
  }
}

///|
fn apply_result(
  d : Diff,
  path : String,
  old : String,
) -> Result[String, ApplyError] {
  Ok(d.apply_one(path, old)) catch {
    e => Err(e)
  }
}

///|
/// 冲突报告压成一行，方便断言「报的是哪个文件哪一行」。
fn conflict_str(r : Result[String, ApplyError]) -> String {
  match r {
    Ok(_) => "ok"
    Err(ApplyConflict(patch_path, file_path, ln, expected, found)) => {
      let got = match found {
        Some(f) => f
        None => "<eof>"
      }
      "\{patch_path}|\{file_path}|\{ln}|\{expected}|\{got}"
    }
  }
}

///|
test "apply a modified file exactly" {
  let d = p(
    text([
      "--- a/f.txt", "+++ b/f.txt", "@@ -1,3 +1,3 @@", " ctx a", "-gone", "+added",
      " ctx b",
    ]),
  )
  let old = text(["ctx a", "gone", "ctx b"])
  assert_eq(d.apply_one("f.txt", old), text(["ctx a", "added", "ctx b"]))
}

///|
test "apply keeps untouched head and tail" {
  let d = p(text(["@@ -2,1 +2,2 @@", "-b", "+B1", "+B2"]))
  assert_eq(
    d.apply_one("f", text(["a", "b", "c"])),
    text(["a", "B1", "B2", "c"]),
  )
}

///|
test "apply tolerates a shifted anchor" {
  // 补丁声明在第 1 行，实际内容在第 4 行；应当平移找到而不是失败
  let d = p(
    text([
      "--- a/f.txt", "+++ b/f.txt", "@@ -1,3 +1,3 @@", " alpha", "-old", "+new",
      " beta",
    ]),
  )
  let old = text(["pad", "pad", "pad", "alpha", "old", "beta"])
  assert_eq(
    d.apply_one("f.txt", old),
    text(["pad", "pad", "pad", "alpha", "new", "beta"]),
  )
}

///|
test "beyond the fuzz window it is a conflict" {
  let d = p(text(["@@ -1,1 +1,1 @@", "-needle", "+N"]))
  let rows : Array[String] = []
  for i in 1..<=(max_fuzz + 2) {
    rows.push(i.to_string())
  }
  assert_eq(
    conflict_str(apply_result(d, "f", rows.join("\n"))),
    "f|f|1|needle|1",
  )
}

///|
test "conflict names the first mismatching line" {
  let d = p(
    text([
      "--- a/f.txt", "+++ b/f.txt", "@@ -1,2 +1,2 @@", " one", "-two", "+TWO",
    ]),
  )
  assert_eq(
    conflict_str(apply_result(d, "f.txt", text(["one", "DIFFERENT"]))),
    "f.txt|f.txt|2|two|DIFFERENT",
  )
}

///|
test "conflict past end of file reports eof" {
  let d = p(text(["@@ -5,1 +5,1 @@", "-five", "+FIVE"]))
  assert_eq(
    conflict_str(apply_result(d, "f", text(["one", "two"]))),
    "f|f|5|five|<eof>",
  )
}

///|
test "apply rejects overlapping hunks" {
  let d = p(
    text(["@@ -1,1 +1,1 @@", "-a", "+A", "@@ -1,1 +1,1 @@", "-a", "+B"]),
  )
  assert_eq(
    conflict_str(apply_result(d, "f", text(["a"]))),
    "f|f|1|hunk overlaps a previous hunk|<eof>",
  )
}

///|
test "pure insertion with zero old_count" {
  let d = p(text(["@@ -2,0 +3,2 @@", "+x", "+y"]))
  assert_eq(d.apply_one("f", text(["a", "b"])), text(["a", "b", "x", "y"]))
}

///|
test "pure deletion with zero new_count" {
  let d = p(text(["@@ -2,2 +1,0 @@", "-b", "-c"]))
  assert_eq(d.apply_one("f", text(["a", "b", "c", "d"])), text(["a", "d"]))
}

///|
test "new file ignores the given old text" {
  let d = p(
    text([
      "diff --git a/n.txt b/n.txt", "new file mode 100644", "--- /dev/null", "+++ b/n.txt",
      "@@ -0,0 +1,2 @@", "+l1", "+l2",
    ]),
  )
  assert_eq(d.apply_one("n.txt", "leftover"), text(["l1", "l2"]))
}

///|
test "deleted file yields no lines" {
  let d = p(
    text([
      "diff --git a/g.txt b/g.txt", "deleted file mode 100644", "--- a/g.txt", "+++ /dev/null",
      "@@ -1,2 +0,0 @@", "-x", "-y",
    ]),
  )
  assert_eq(d.apply_one("g.txt", text(["x", "y"])), "")
}

///|
test "binary and mode-only pass the text through" {
  let d = p(
    text([
      "diff --git a/logo.png b/logo.png", "Binary files a/logo.png and b/logo.png differ",
      "diff --git a/s.sh b/s.sh", "old mode 100644", "new mode 100755",
    ]),
  )
  assert_eq(d.apply_one("logo.png", "not really png"), "not really png")
  assert_eq(d.apply_one("s.sh", "echo hi"), "echo hi")
}

///|
test "apply_all maps each path to its new content" {
  let d = p(
    text([
      "diff --git a/x.txt b/x.txt", "--- a/x.txt", "+++ b/x.txt", "@@ -1,1 +1,1 @@",
      "-x", "+X", "diff --git a/y.txt b/y.txt", "new file mode 100644", "--- /dev/null",
      "+++ b/y.txt", "@@ -0,0 +1,1 @@", "+made",
    ]),
  )
  let olds : Map[String, String] = { "x.txt": "x" }
  let news = d.apply_all(olds)
  assert_eq(news["x.txt"], "X")
  assert_eq(news["y.txt"], "made")
}

///|
test "reverse undoes what apply did" {
  let d = p(
    text([
      "--- a/f.txt", "+++ b/f.txt", "@@ -1,3 +1,3 @@", " ctx a", "-gone", "+added",
      " ctx b",
    ]),
  )
  let old = text(["ctx a", "gone", "ctx b"])
  let applied = d.apply_one("f.txt", old)
  assert_eq(d.reverse().apply_one("f.txt", applied), old)
}

///|
test "reverse round-trips an insertion and a deletion" {
  let ins = p(text(["@@ -1,0 +2,2 @@", "+x", "+y"]))
  let after = ins.apply_one("f", text(["a"]))
  assert_eq(after, text(["a", "x", "y"]))
  assert_eq(ins.reverse().apply_one("f", after), text(["a"]))

  let del = p(text(["@@ -2,2 +1,0 @@", "-b", "-c"]))
  let gone = del.apply_one("f", text(["a", "b", "c"]))
  assert_eq(gone, "a")
  assert_eq(del.reverse().apply_one("f", gone), text(["a", "b", "c"]))
}

///|
test "reverse swaps the sides and recomputes counts" {
  let d = p(
    text([
      "diff --git a/f b/f", "new file mode 100644", "--- /dev/null", "+++ b/f", "@@ -0,0 +1,2 @@",
      "+p", "+q",
    ]),
  )
  let r = d.reverse()
  assert_eq(r.files.length(), 1)
  let f = r.files[0]
  assert_eq(f.status, Deleted)
  assert_eq(f.new_path, "/dev/null")
  assert_eq(f.hunks[0].old_start, 1)
  assert_eq(f.hunks[0].old_count, 2)
  assert_eq(f.hunks[0].new_count, 0)
}

///|
test "to_unified output re-parses to the same structure" {
  let d = p(
    text([
      "diff --git a/f.txt b/f.txt", "index 1234567..89abcde 100644", "--- a/f.txt",
      "+++ b/f.txt", "@@ -1,3 +1,4 @@ fn main", " ctx a", "-gone", "+added", "+extra",
      " ctx b",
    ]),
  )
  assert_eq(p(d.to_unified()), d)
}

///|
test "to_unified round-trips rename, delete and new-file records" {
  let d = p(
    text([
      "diff --git a/old.txt b/new.txt", "similarity index 90%", "rename from old.txt",
      "rename to new.txt", "--- a/old.txt", "+++ b/new.txt", "@@ -1,1 +1,1 @@", "-r",
      "+R", "diff --git a/gone.txt b/gone.txt", "deleted file mode 100644", "--- a/gone.txt",
      "+++ /dev/null", "@@ -1,1 +0,0 @@", "-bye", "diff --git a/brand.txt b/brand.txt",
      "new file mode 100644", "--- /dev/null", "+++ b/brand.txt", "@@ -0,0 +1,1 @@",
      "+hi",
    ]),
  )
  assert_eq(p(d.to_unified()), d)
}

///|
test "to_unified keeps the no-newline marker on its side" {
  let d = p(
    text([
      "--- a/f.txt", "+++ b/f.txt", "@@ -1,1 +1,1 @@", "-old", "\\ No newline at end of file",
      "+new", "\\ No newline at end of file",
    ]),
  )
  let again = p(d.to_unified())
  assert_eq(again, d)
  let h = again.files[0].hunks[0]
  assert_true(h.no_newline_old)
  assert_true(h.no_newline_new)
}

///|
test "empty diff serializes to empty text" {
  assert_eq(Diff::empty().to_unified(), "")
  assert_eq(p(""), Diff::empty())
}

///|
test "bare hunk keeps its placeholder name in apply_all" {
  let d = p(text(["@@ -1,1 +1,1 @@", "-a", "+b"]))
  let olds : Map[String, String] = { "": "a" }
  let news = d.apply_all(olds)
  assert_eq(news["(unnamed)"], "b")
}

///|
test "apply_all names a bare hunk in conflict reports" {
  let d = p(text(["@@ -1,1 +1,1 @@", "-needle", "+N"]))
  let olds : Map[String, String] = { "": "DIFFERENT" }
  let r = try {
    let _ = d.apply_all(olds)
    "ok"
  } catch {
    ApplyConflict(patch_path, file_path, ln, expected, _) =>
      "\{patch_path}|\{file_path}|\{ln}|\{expected}"
  }
  assert_eq(r, "(unnamed)|(unnamed)|1|needle")
}

///|
test "to_unified keeps a bare hunk bare" {
  let d = p(text(["@@ -1,1 +1,1 @@", "-a", "+b"]))
  assert_eq(d.to_unified(), "@@ -1,1 +1,1 @@\n-a\n+b\n")
  assert_eq(p(d.to_unified()), d)
}
