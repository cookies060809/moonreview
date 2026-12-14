// patch 的另一半：把解析好的 Diff 应用回文本，以及反向操作。
//
// 解析器负责「读 diff」，这一层负责「用 diff」。全是纯函数：
// 输入旧文本和结构化结果，输出新文本，或者带上下文的冲突报告。
//
// 语义对齐 GNU patch 的常用行为：hunk 声明的行号只是锚点，锚点上
// 内容对不上时在小范围内平移重试（偏移容差），实在找不到才算冲突。
// 这样 AI 评审场景里「模型给的行号差几行」不会直接变成失败。

///|
/// 应用失败。`ApplyConflict(patch_path, file_path, old_lineno, expected, found)`：
/// 在 `file_path` 的改动前第 `old_lineno` 行附近找不到补丁要求的内容；
/// `expected` 是第一个对不上的期望行，`found` 是该位置实际的行
/// （None 表示那个位置已经没有行了）。
pub suberror ApplyError {
  ApplyConflict(String, String, Int, String, String?)
} derive(Eq, Debug)

///|
pub extend ApplyError with Eq::{equal, not_equal}

///|
pub extend ApplyError with Debug::{to_repr}

///|
/// 找不到落点时构造冲突描述：优先报告锚点窗口内第一处内容不符的行，
/// 位置越过文件末尾就报 `<eof>`。
fn conflict_at(
  patch_path : String,
  file_path : String,
  old : Array[String],
  want : Array[String],
  h : Hunk,
) -> ApplyError {
  let base = h.old_start - 1
  let mut i = 0
  while i < want.length() {
    let idx = base + i
    if idx < 0 || idx >= old.length() {
      return ApplyConflict(
        patch_path,
        file_path,
        h.old_start + i,
        want[i],
        None,
      )
    }
    if old[idx] != want[i] {
      return ApplyConflict(
        patch_path,
        file_path,
        h.old_start + i,
        want[i],
        Some(old[idx]),
      )
    }
    i = i + 1
  }
  ApplyConflict(patch_path, file_path, h.old_start, "<eof>", None)
}

///|
/// 最多向前后各平移几行去找匹配。超过这个范围说明这份补丁
/// 和目标文件已经差得太远，继续猜不如报冲突。
let max_fuzz : Int = 20

///|
fn lines_of(text : String) -> Array[String] {
  if text == "" {
    []
  } else {
    split_lines(text)
  }
}

///|
/// hunk 里属于「改动前」的那一侧：上下文 + 删除行，顺序即出现顺序。
fn hunk_old_side(h : Hunk) -> Array[String] {
  h.lines.filter_map(fn(l) {
    match l.kind {
      Added => None
      _ => Some(l.content)
    }
  })
}

///|
/// hunk 里属于「改动后」的那一侧：上下文 + 新增行。
fn hunk_new_side(h : Hunk) -> Array[String] {
  h.lines.filter_map(fn(l) {
    match l.kind {
      Removed => None
      _ => Some(l.content)
    }
  })
}

///|
/// 把一个 hunk 定位到 `old` 上，返回（起始下标, 改动后的行, 平移量）。
///
/// 声明行号只是锚点：先把它夹进合法范围——纯插入到文件末尾时 git 写的是
/// `old_start = 行数 + 1`，不夹就永远越界——再按 0,+1,-1,+2,-2… 扩到
/// ±max_fuzz 找逐行相等的落点。找不到返回 None，由调用方报冲突。
fn place_hunk(old : Array[String], h : Hunk) -> (Int, Array[String], Int)? {
  let want = hunk_old_side(h)
  let new_side = hunk_new_side(h)
  let n = want.length()
  let hi = old.length() - n
  // 纯插入（n==0）的声明行号本来就是「在第几行之后插入」，越过文件
  // 末尾时夹到末尾即可；有内容要匹配时才允许往前挪到最后一个合法落点。
  let lo = if n == 0 { old.length() } else if hi < 0 { 0 } else { hi }
  // 纯插入时 hunk 里没有「改动前」的行，old_start 按 unified diff 约定
  // 是「在这一行之后插入」，直接当作 0 基下标；有内容匹配时才是起始行 - 1。
  let raw = if n == 0 { h.old_start } else { h.old_start - 1 }
  let base = if raw > lo { lo } else if raw < 0 { 0 } else { raw }
  let mut delta = 0
  while delta <= max_fuzz {
    let order : Array[Int] = if delta == 0 { [0] } else { [delta, 0 - delta] }
    for cand in order {
      let start = base + cand
      if start >= 0 && start + n <= old.length() {
        let mut ok = true
        for k in 0..<n {
          if old[start + k] != want[k] {
            ok = false
            break
          }
        }
        if ok {
          return Some((start, new_side, cand))
        }
      }
    }
    delta = delta + 1
  }
  None
}

///|
/// 把一个文件的 hunks 依次落到旧文本行上，得到新文本行。
/// 每个 hunk 独立寻址；后面的 hunk 落在已输出区域内算重叠冲突。
/// `file_path` 用调用方解析好的名字——裸 hunk 的 `display_path()` 是空的，
/// 冲突报告不能跟着空。
fn apply_file_text(
  patch_path : String,
  file_path : String,
  old : Array[String],
  hunks : Array[Hunk],
) -> Array[String] raise ApplyError {
  let out : Array[String] = []
  let mut cursor = 0
  for h in hunks {
    let (start, new_side, _offset) = match place_hunk(old, h) {
      None => raise conflict_at(patch_path, file_path, old, hunk_old_side(h), h)
      Some(p) => p
    }
    if start < cursor {
      raise ApplyConflict(
        patch_path,
        file_path,
        h.old_start,
        "hunk overlaps a previous hunk",
        None,
      )
    }
    while cursor < start {
      out.push(old[cursor])
      cursor = cursor + 1
    }
    for l in new_side {
      out.push(l)
    }
    cursor = cursor +
      h.removed_count() +
      h.lines.filter(fn(l) { l.kind == Context }).length()
  }
  while cursor < old.length() {
    out.push(old[cursor])
    cursor = cursor + 1
  }
  out
}

///|
/// 把这个文件记录的改动应用到旧文本上，得到新文本的行。
///
/// 新增文件忽略传入文本（按空处理），删除文件返回空。
/// 二进制文件和纯权限变更原样透传。
pub fn FileDiff::apply_to(
  self : FileDiff,
  old_text : String,
) -> Array[String] raise ApplyError {
  self.apply_to_as("", old_text)
}

///|
/// `fallback` 是调用方给的路径：裸 hunk（没有 `---/+++` 头）解析出来
/// 路径是空串，报错时总得有个名字；调用方也没给时退回占位名。
fn FileDiff::apply_to_as(
  self : FileDiff,
  fallback : String,
  old_text : String,
) -> Array[String] raise ApplyError {
  let path = if self.display_path() == "" {
    if fallback == "" {
      self.display_label()
    } else {
      fallback
    }
  } else {
    self.display_path()
  }
  if self.binary || self.status == ModeOnly {
    lines_of(old_text)
  } else if self.status == Deleted {
    []
  } else if self.status == NewFile {
    apply_file_text(path, path, [], self.hunks)
  } else {
    apply_file_text(path, path, lines_of(old_text), self.hunks)
  }
}

///|
/// 把整份 diff 应用到一组旧文本上：`olds[path]` 是该路径改动前的内容。
/// 返回改动后的内容，键同样是路径。缺旧文本的文件按空文件处理——
/// 这正好符合新增文件；删除与改名以 `new_path` 为键。
pub fn Diff::apply_all(
  self : Diff,
  olds : Map[String, String],
) -> Map[String, String] raise ApplyError {
  let out : Map[String, String] = Map([], capacity=self.files.length())
  for f in self.files {
    let label = f.display_label()
    let key = if f.status == Renamed || f.status == Copied {
      f.old_path
    } else {
      label
    }
    let old_text = match olds.get(key) {
      Some(t) => t
      None =>
        match olds.get(f.display_path()) {
          Some(t) => t
          None => ""
        }
    }
    let lines = f.apply_to(old_text)
    let name = if f.status == Deleted { "/dev/null" } else { label }
    out[name] = lines.join("\n")
  }
  out
}

///|
/// 单文件便捷入口：旧文本进，新文本出。diff 里有多个文件时只看
/// 路径匹配的那个；没有匹配则原样返回。
pub fn Diff::apply_one(
  self : Diff,
  path : String,
  old_text : String,
) -> String raise ApplyError {
  let mut result = old_text
  for f in self.files {
    // 无名记录来自没有 `---/+++` 头的裸 hunk：调用方给的路径就是它的名字
    let anonymous = f.old_path == "" && f.new_path == ""
    if anonymous || f.display_path() == path || f.old_path == path {
      result = f.apply_to_as(path, result).join("\n")
    }
  }
  result
}

///|
/// 反向补丁：新旧两侧互换，可以把已应用的改动撤回。
///
/// 行号在这里重算而不是照抄：反向之后原来的 new_* 变 old_*。
/// 语义等价于 `git apply -R` 的数据准备步骤。
pub fn Diff::reverse(self : Diff) -> Diff {
  let files : Array[FileDiff] = []
  for f in self.files {
    let hunks : Array[Hunk] = []
    for h in f.hunks {
      let lines : Array[Line] = []
      let mut old_ln = h.new_start
      let mut new_ln = h.old_start
      for l in h.lines {
        match l.kind {
          Context => {
            lines.push({
              kind: Context,
              content: l.content,
              old_lineno: Some(old_ln),
              new_lineno: Some(new_ln),
            })
            old_ln = old_ln + 1
            new_ln = new_ln + 1
          }
          Added => {
            lines.push({
              kind: Removed,
              content: l.content,
              old_lineno: Some(old_ln),
              new_lineno: None,
            })
            old_ln = old_ln + 1
          }
          Removed => {
            lines.push({
              kind: Added,
              content: l.content,
              old_lineno: None,
              new_lineno: Some(new_ln),
            })
            new_ln = new_ln + 1
          }
        }
      }
      hunks.push({
        old_start: h.new_start,
        old_count: h.new_count,
        new_start: h.old_start,
        new_count: h.old_count,
        heading: h.heading,
        lines,
        no_newline_old: h.no_newline_new,
        no_newline_new: h.no_newline_old,
      })
    }
    let status = match f.status {
      NewFile => Deleted
      Deleted => NewFile
      s => s
    }
    files.push({
      old_path: f.new_path,
      new_path: f.old_path,
      status,
      binary: f.binary,
      old_mode: f.new_mode,
      new_mode: f.old_mode,
      hunks,
    })
  }
  { files, }
}

///|
fn Line::unified(self : Line) -> String {
  self.kind.prefix() + self.content
}

///|
fn Hunk::to_unified(self : Hunk) -> String {
  let out : Array[String] = []
  let hint = if self.heading == "" { "" } else { " \{self.heading}" }
  out.push(
    "@@ -\{self.old_start},\{self.old_count} +\{self.new_start},\{self.new_count} @@\{hint}",
  )
  // `\ No newline` 必须紧跟它修饰的那一行：parse_hunk 靠前一行的
  // kind 决定记在 old 侧还是 new 侧。两侧都有改动行时只能各写一次，
  // 所以逐行输出、在该行后面补标记。
  let mut marked_old = false
  let mut marked_new = false
  for l in self.lines {
    out.push(l.unified())
    let needs = (l.kind == Removed && self.no_newline_old && !marked_old) ||
      (l.kind == Added && self.no_newline_new && !marked_new) ||
      (l.kind == Context && self.no_newline_old && self.no_newline_new)
    if needs {
      out.push("\\ No newline at end of file")
      if l.kind == Removed {
        marked_old = true
      } else if l.kind == Added {
        marked_new = true
      }
    }
  }
  if (self.no_newline_old && !marked_old) ||
    (self.no_newline_new && !marked_new) {
    out.push("\\ No newline at end of file")
  }
  out.join("\n")
}

///|
/// 序列化回 unified diff 文本。产物保证能被 `parse_diff` 重新读回
/// 同一套结构（round-trip），所以这里写的是规范形式：计数一律带逗号。
pub fn Diff::to_unified(self : Diff) -> String {
  let out : Array[String] = []
  for f in self.files {
    // 裸 hunk 没有文件头：只写 @@ 块，不能凭空造出 `a/` `b/` 这样的空路径
    let anonymous = f.old_path == "" && f.new_path == ""
    if !anonymous {
      out.push("diff --git a/\{f.old_path} b/\{f.new_path}")
      match f.status {
        NewFile => {
          let m = f.new_mode.unwrap_or("100644")
          out.push("new file mode \{m}")
        }
        Deleted => {
          let m = f.old_mode.unwrap_or("100644")
          out.push("deleted file mode \{m}")
        }
        Renamed | Copied => {
          let (kw, from, to) = if f.status == Renamed {
            ("rename", f.old_path, f.new_path)
          } else {
            ("copy", f.old_path, f.new_path)
          }
          out.push("\{kw} from \{from}")
          out.push("\{kw} to \{to}")
        }
        ModeOnly => {
          let om = f.old_mode.unwrap_or("100644")
          let nm = f.new_mode.unwrap_or("100644")
          out.push("old mode \{om}")
          out.push("new mode \{nm}")
        }
        Modified => ()
      }
    }
    if f.binary {
      if !anonymous {
        out.push("Binary files a/\{f.old_path} and b/\{f.new_path} differ")
      }
    } else if !f.hunks.is_empty() {
      if !anonymous {
        out.push("--- a/\{f.old_path}")
        out.push("+++ b/\{f.new_path}")
      }
      for h in f.hunks {
        out.push(h.to_unified())
      }
    }
  }
  let body = out.join("\n")
  if body == "" {
    ""
  } else {
    body + "\n"
  }
}
