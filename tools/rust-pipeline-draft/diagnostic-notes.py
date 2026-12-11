from pathlib import Path
import shutil

scratch=Path(__file__).parent
root=Path('crates/holbuild-driver/src')
shutil.copyfile(scratch/'delimiters.rs',root/'delimiters.rs')
p=root/'main.rs'
s=p.read_text().replace('mod deps_checkpoint;', 'mod delimiters;\nmod deps_checkpoint;')
p.write_text(s)

p=root/'diagnostics.rs'
s=p.read_text().replace('use crate::proof_analysis::', 'use crate::delimiters::{Position, append_note};\nuse crate::proof_analysis::',1)
a=s.index('fn static_error(')
s=s[:a]+'''pub(crate) fn annotate_analysed_error(path: &Path, source: &str, text: &mut String) {
    let source_prefix = format!("source: {}:", path.display());
    let lines: Vec<_> = text.lines().collect();
    if let Some((source_position, message)) = lines.windows(2).find_map(|pair| {
        let [header, location] = pair else { return None };
        let message = header.strip_prefix("HOL source parse error: ")?;
        if !location.starts_with(&source_prefix) {
            return None;
        }
        let position = Position::parse(location.strip_prefix("source: ")?)?;
        Some((position, message))
    }) {
        let mut note = String::new();
        append_note(&mut note, path, source, message, &source_position);
        if !note.is_empty() {
            if !text.ends_with('\\n') {
                text.push('\\n');
            }
            text.push_str(note.trim_start_matches('\\n'));
        }
    }
}

fn child_parse_error<'a>(path: &Path, line: &'a str) -> Option<(Position<'a>, &'a str)> {
    let (location, message) = line.split_once(": parse error: ")?;
    let position = Position::parse(location)?;
    (Path::new(position.path).file_name() == path.file_name()).then_some((position, message))
}

'''+s[a:]
a=s.index('    let (file, number) = error_location(lines[index])?;')
s=s[:a]+'''    if let Some((position, message)) = child_parse_error(path, lines[index]) {
        append_note(&mut text, path, source, message, &position);
    }
'''+s[a:]
p.write_text(s)

p=root/'theory.rs'
s=p.read_text()
s=s.replace('self.proof_analysis(input.analysis, input.options)?', 'self.proof_analysis(input.analysis, input.options, &run.source_text)?')
s=s.replace('self.proof_analysis(analysis, options)', 'self.proof_analysis(analysis, options, &run.source_text)')
s=s.replace('''        options: &ExecutionOptions,
    ) -> Result<ProofAnalysis>''','''        options: &ExecutionOptions,
        text: &str,
    ) -> Result<ProofAnalysis>''',1)
a=s.index('        if let Some(error) = &result.termination_error')
b=s.index('        if !result.errors.is_empty()',a)
block=s[a:b].replace('if let Some(error) = &result.termination_error', 'if let Some(error) = &mut result.termination_error')
block=block.replace('            eprintln!', '            diagnostics::annotate_analysed_error(&self.node.source.path, text, error);\n            eprintln!',1)
s=s[:a]+block+'''        for error in &mut result.errors {
            diagnostics::annotate_analysed_error(&self.node.source.path, text, error);
        }
'''+s[b:]
p.write_text(s)

p=root/'proof_deferrals.rs'
if p.is_file():
    s=p.read_text().replace('use crate::prelude::sml_string;', 'use crate::delimiters::comment_end;\nuse crate::prelude::sml_string;')
    a=s.index('fn comment_end(')
    b=s.index('fn string_end(',a)
    s=s[:a]+s[b:]
    p.write_text(s)

p=Path('tests/cases/unclosed-delimiter/test.sh')
s=p.read_text()
a=s.index('cat > "$tmpdir/lexical-scan.sml"')
b=s.index('# A worker keeps the note',a)
s=s[:a]+s[b:]
p.write_text(s)
