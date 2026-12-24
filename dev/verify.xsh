let root = e"X1_ROOT"?
let runtime = fp"{root}/.work/tmp/xsh/target/debug/xsh"
let grader = process.script_path()?.parent() / "grade.xsh"
run $runtime $grader -- @args
