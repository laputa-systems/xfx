use archive

proc extract_archive(source: Path, destination: Path) {
  archive.extract(source, destination, .Zip, collision: .Refuse, links: .Refuse, special: .Refuse)
}

match extract_archive(fp"{args[0]}", fp"{args[1]}") {
  Ok(_) => { exit 0 }
  Err(failure) => {
    eprint f"buildlib-tasks: cannot extract buildlib XSH archive: {failure.message}"
    exit 1
  }
}
