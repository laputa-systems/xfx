const XMCP = "ca8ea90dedc57524ec0ad844760a19be71d34b5a"

const BUILDLIB = "7f43a4dbdd7d4503b1a7a2d38ae5ffcbd0df1137f7f9dd6e1c728ef7912db53f"
const EXPORT = "c5a3921dd1a40ccb59f59bc8255c603dafeb15a06383eefba97b16144b87880d"

cli main(repo: Path, tools: Path, library: Path) {
  tempdir dir {
    let archive_file = dir / "xmcp.tar"
    let modules = dir / "modules"
    let bundle = library.read_bytes()?
    fail "Buildlib archive digest mismatch" unless hash.sha256(bundle).hex() == BUILDLIB
    let builder = dir / "builder"
    archive.extract(bundle, builder, .Zip, members: [p"safe_extract.xsh", p"targets.xsh"])
    let assemble = builder / "assemble.xsh"
    assemble.write(p"fixtures/assemble.xsh".read_text()?)
    (builder / "xsht-config.ini").write("module_path = .\n")
    run git -C $repo -c tar.umask=0002 archive --format=tar -o $archive_file $XMCP LICENSE mcp.xsh mcp
    fail "XMCP export digest mismatch" unless hash.sha256(archive_file)?.hex() == EXPORT
    let checker = tools / "xsht"
    let runtime = tools / "xsh"
    run env -i XSH_PREPARED_CACHE=off $checker check $assemble
    run env -i XSH_PREPARED_CACHE=off $runtime $assemble -- $archive_file $modules
    let entry = dir / "app.xsh"
    entry.write(p"fixtures/xmcp.xsh".read_text()?)
    (dir / "xsht-config.ini").write("module_path = modules\n")
    run env -i XSH_PREPARED_CACHE=off $checker check $entry
    run env -i XSH_PREPARED_CACHE=off $runtime $entry
    let shadow = dir / "shadow"
    (shadow / "mcp").mkdir()
    (shadow / "mcp/client.xsh").write("")
    let redirected = run.capture --text env -i XSH_PREPARED_CACHE=off XSH_MODULE_PATH=$shadow $runtime $entry
    assert redirected.status.exit_code()? == 2
    (modules / "mcp/client.xsh").remove()
    let missing = run.capture --text env -i XSH_PREPARED_CACHE=off $runtime $entry
    assert missing.status.exit_code()? == 2
  }
}
