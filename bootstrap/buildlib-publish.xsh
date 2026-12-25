use fs

match fs.rename_noreplace(fp"{args[0]}", fp"{args[1]}") {
  Ok(_) => { exit 0 }
  Err(failure) => {
    eprint $failure.message
    exit 1
  }
}
