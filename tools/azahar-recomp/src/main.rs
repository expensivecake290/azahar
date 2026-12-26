// Licensed under GPLv3 or any later version. See LICENSE.txt.
use recomp3ds::discover::{self, Function, Mode, Program, Source};
use recomp3ds::{abi, codegen, image, rom};
use std::collections::BTreeSet;
use std::error::Error;
use std::fs;
use std::path::Path;
use std::process::Command;

// Match the host's conservative A32 filter. The host checks live bytes and
// decodes the block again independently before committing any registers.
fn supported(op: u32) -> bool {
    if op >> 28 == 15 || (op >> 12) & 15 == 15 {
        return false;
    }
    op & 0x0f300000 == 0x05100000
        || (op & 0x0c000000 == 0
            && op & 0x01900000 != 0x01000000
            && (op & 0x02000000 != 0 || op & 0x10 == 0))
}

// Emit only the prefix that can execute before handing control back to
// Dynarmic. Never overlap another native entry or cross a guest page.
fn blocks(program: &Program) -> discover::Analysis {
    let mut analysis = discover::analyze(program);
    let mut starts = BTreeSet::new();
    let mut instructions = BTreeSet::new();
    for (&entry, function) in &analysis.functions {
        if function.mode != Mode::Arm {
            continue;
        }
        starts.insert(entry);
        for &pc in &function.instructions {
            instructions.insert(pc);
            // An SVC frequently ends a Dynarmic timeslice.
            if program
                .text
                .read32(pc)
                .is_some_and(|op| op & 0x0f000000 == 0x0f000000)
            {
                starts.insert(pc + 4);
            }
        }
    }
    analysis.functions.clear();
    for &entry in &starts {
        let mut ops = Vec::new();
        for i in 0..64 {
            let Some(pc) = entry.checked_add(i * 4) else {
                break;
            };
            if pc >> 12 != entry >> 12
                || (i != 0 && starts.contains(&pc))
                || !instructions.contains(&pc)
            {
                break;
            }
            let Some(op) = program.text.read32(pc) else {
                break;
            };
            let branch = op & 0x0e000000 == 0x0a000000 && op >> 28 != 15;
            if !branch && !supported(op) {
                break;
            }
            ops.push(pc);
            if branch {
                break;
            }
        }
        if !ops.is_empty() {
            analysis.functions.insert(
                entry,
                Function {
                    source: Source::Entry,
                    mode: Mode::Arm,
                    instructions: ops,
                    labels: BTreeSet::from([entry]),
                },
            );
        }
    }
    analysis
}

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<_> = std::env::args_os().collect();
    if args.len() != 3 {
        return Err("usage: azahar-recomp GAME OUTPUT_DIRECTORY".into());
    }
    let dir = Path::new(&args[2]);
    let title = rom::Title::load(&args[1])?;
    let program = image::Image::from_title(&title)?.into_program(&[], &[]);
    let analysis = blocks(&program);
    if analysis.functions.is_empty() {
        return Err("No eligible A32 blocks".into());
    }
    println!("{} eligible A32 blocks", analysis.functions.len());
    let unit = codegen::Unit {
        module: None,
        program: &program,
        analysis: &analysis,
    };
    let mut sources = Vec::new();
    for (name, contents) in codegen::generate(&[unit], &[]) {
        fs::write(dir.join(&name), contents)?;
        if name.ends_with(".c") {
            sources.push(name);
        }
    }
    // Use a single compiler at a time to leave RAM and cores for gameplay.
    let result = Command::new("/usr/bin/clang")
        .current_dir(dir)
        .args([
            "-dynamiclib",
            "-O1",
            "-ffp-contract=off",
            "-fvisibility=hidden",
            "-w",
        ])
        .args(sources)
        .arg("-o")
        .arg(abi::library_name(title.program_id()))
        .status()?;
    if !result.success() {
        return Err("Clang could not compile the native game code".into());
    }
    Ok(())
}
