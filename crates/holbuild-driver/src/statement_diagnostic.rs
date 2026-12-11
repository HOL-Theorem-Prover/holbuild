use std::fmt::Write as _;
use std::path::Path;

use crate::diagnostics::{excerpt, locate};
use crate::prelude::sml_string;
use crate::proof_analysis::ProofAnalysis;

const HEADER: &str = "Exception raised at Q.store_thm_at:";
const MARKER: &str = "holbuild terminal theorem statement error: ";

pub(crate) fn child_policy() -> String {
    let shim = |typed_term: &str, declaration_context: &str| {
        let header = sml_string(HEADER);
        let marker = sml_string(&format!("\n{MARKER}"));
        format!(
            r#"structure HolbuildLocatedStatementDiagnostics = struct
fun wrap e = Feedback.wrap_exn "Q" "store_thm_at" e
fun render loc binding e =
  let val wrapped = wrap e in
    if !Globals.interactive orelse OS.Process.getEnv "HOLBUILD_STATEMENT_ERROR" <> SOME "1"
    then Feedback.render_exn wrapped
    else
      let val text = Feedback.exn_to_string wrapped
          val _ = TextIO.flushOut TextIO.stdOut
          val _ = Feedback.output_ERR text
      in
        (case (loc, String.tokens (fn c => c = #"\n") text) of
           (DB_dtype.Located {{scriptpath, linenum, exact = true}}, header :: origin :: _) =>
             if !Feedback.emit_ERR andalso header = {header} then
               let val name = Substring.string (Substring.takel (fn c => c <> #"[") (Substring.full binding))
                   val location = String.concatWith "\t"
                     [String.toString scriptpath, String.toString name, Int.toString linenum, String.toString origin]
               in TextIO.output (TextIO.stdErr, {marker} ^ location ^ "\n");
                  TextIO.flushOut TextIO.stdErr
               end
             else ()
         | _ => ());
        OS.Process.exit OS.Process.failure
      end
  end
end
structure Q = struct open Q
fun store_thm_at loc (s,q,t){declaration_context} =
  let val term = ({typed_term} q Type.bool
                   handle e => HolbuildLocatedStatementDiagnostics.render loc s e)
  in boolLib.store_thm_at loc (s,term,t){declaration_context}
       handle e => Feedback.render_exn (HolbuildLocatedStatementDiagnostics.wrap e)
  end
end"#
        )
    };
    let modern = sml_string(&shim("Parse.typedTerm_in ctxt", " ctxt"));
    let legacy = sml_string(&shim("Parse.typedTerm", ""));
    let choose = format!(
        "if Option.isSome (#lookupVal (PolyML.NameSpace.Structures.contents parse) \"typedTerm_in\") \
         then CompilerSpecific.quietbind {modern} else CompilerSpecific.quietbind {legacy}"
    );
    format!(
        "val _ = if Option.isSome (#lookupStruct PolyML.globalNameSpace \"HolbuildLocatedStatementDiagnostics\") \
         then () else (case #lookupStruct PolyML.globalNameSpace \"Parse\" of \
         SOME parse => {choose} | NONE => ());\n",
    )
}

pub(crate) fn has_terminal_marker(log: &str) -> bool {
    terminal_marker(log.lines()).is_some()
}

fn terminal_marker<'a>(lines: impl DoubleEndedIterator<Item = &'a str>) -> Option<&'a str> {
    for line in lines.rev() {
        if let Some(marker) = line.strip_prefix(MARKER) {
            return Some(marker);
        }
        if !line.trim().is_empty() && !line.starts_with("holbuild ") {
            return None;
        }
    }
    None
}

pub(crate) fn append_location(
    output: &mut String,
    path: &Path,
    source: &str,
    name: &str,
    scan: &ProofAnalysis,
    lines: &[&str],
) {
    if let Some((theorem, line)) = statement_position(source, name, scan, lines) {
        writeln!(
            output,
            "theorem: {theorem} (line {line})\nsource: {}:{line}",
            path.display()
        )
        .ok();
        excerpt(output, source, line, line, None);
    }
}

fn statement_position<'a>(
    source: &str,
    name: &str,
    scan: &'a ProofAnalysis,
    lines: &[&str],
) -> Option<(&'a str, usize)> {
    let terminal = terminal_marker(lines.iter().copied())?;
    let fields = terminal.split('\t').collect::<Vec<_>>();
    let [file, binding, declared_line, marked_origin] = fields.as_slice() else {
        return None;
    };
    if *file != sml_frame(name) {
        return None;
    }
    let origin = lines.windows(2).rev().find_map(|pair| match pair {
        [header, origin] if *header == HEADER => Some(*origin),
        _ => None,
    })?;
    if *marked_origin != sml_frame(origin) {
        return None;
    }
    let location = origin.split(':').nth(1)?;
    let offsets = statement_offsets(source, location)?;
    let declared_line = declared_line.parse::<usize>().ok()?;
    let mut candidates = scan.proofs.iter().filter(|step| {
        let proof = &step.declaration;
        proof.kind == "theorem"
            && offsets
                .iter()
                .all(|offset| (proof.position.start..proof.position.tactic.start).contains(offset))
    });
    let position = &candidates.next()?.declaration.position;
    if candidates.next().is_some() || *binding != sml_frame(&position.name) {
        return None;
    }
    let header = source.get(position.start..position.tactic.start)?;
    let (_, identifier) = header.split_once(char::is_whitespace)?;
    let prefix = header.len() - identifier.len();
    let byte = skip_header_layout(header, prefix);
    if !header.get(byte..)?.starts_with(&position.name)
        || locate(source, position.start + byte).0 != declared_line
    {
        return None;
    }
    Some((&position.name, locate(source, position.start).0))
}

fn sml_frame(text: &str) -> String {
    let quoted = sml_string(text);
    quoted[1..quoted.len() - 1].to_owned()
}

fn skip_header_layout(header: &str, mut index: usize) -> usize {
    while let Some(tail) = header.get(index..) {
        index += tail.len() - tail.trim_start().len();
        if header.as_bytes()[index..].starts_with(b"(*") {
            index = crate::delimiters::comment_end(header.as_bytes(), index + 2);
        } else {
            break;
        }
    }
    index
}

fn statement_offsets(source: &str, location: &str) -> Option<Vec<usize>> {
    let words = location
        .split(|c: char| c.is_whitespace() || c == ',' || c == '-')
        .filter(|word| !word.is_empty())
        .collect::<Vec<_>>();
    let base = usize::from(!location.contains("frag "));
    let offsets = words
        .windows(4)
        .filter(|words| words[0] == "line" && words[2].starts_with("character"))
        .map(|words| {
            let line = words[1].parse::<usize>().ok()?.checked_sub(1)?;
            let col = words[3]
                .parse::<usize>()
                .ok()?
                .checked_add(base)?
                .checked_sub(1)?;
            let mut lines = source.split('\n');
            let offset = lines
                .by_ref()
                .take(line)
                .map(|row| row.len() + 1)
                .sum::<usize>();
            let row = lines.next()?;
            (col <= row.len()).then_some(offset + col)
        })
        .collect::<Option<Vec<_>>>()?;
    (!offsets.is_empty()).then_some(offsets)
}
