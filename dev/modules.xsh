const XMCP = "ca8ea90dedc57524ec0ad844760a19be71d34b5a"

cli main(repo: Path, tools: Path) {
  tempdir dir {
    let archive_file = dir / "xmcp.tar"
    let modules = dir / "modules"
    modules.mkdir()
    run git -C $repo archive --format=tar -o $archive_file $XMCP LICENSE mcp.xsh mcp
    archive.extract(archive_file, modules, .Tar)
    let entry = dir / "app.xsh"
    entry.write(p"fixtures/xmcp.xsh".read_text()?)
    (dir / "xsht-config.ini").write("module_path = modules\n")
    let checker = tools / "xsht"
    let runtime = tools / "xsh"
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
