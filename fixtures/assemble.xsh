use safe_extract

proc accept(members: List[safe_extract.Member]) {
  for member in members {
    match member.kind {
      safe_extract.File => ()
      safe_extract.Directory => ()
      else => fail f"unexpected link in XMCP export: {member.name}"
    }
  }
}

cli main(source: Path, destination: Path) {
  safe_extract.extract(source, destination, accept)
}
