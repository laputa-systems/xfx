use json
use process
use time
use tools.edit
use tools.shell

type ShellPayload = {exit_code: Int?, signal: Int?, stdout: Str, stderr: Str, truncated: Bool}

test edit_write_file_and_edit_file_round_trip {
  tempdir dir {
    cd (dir) {
      let created = edit.perform("c1", "write_file", "{\"path\":\"note.txt\",\"content\":\"hello world\\n\"}")?
      assert created.success
      assert (dir / "note.txt").read_text()? == "hello world\n"
      let replaced = edit.perform("c2", "edit_file", "{\"path\":\"note.txt\",\"old_string\":\"world\",\"new_string\":\"there\"}")?
      assert replaced.success
      assert (dir / "note.txt").read_text()? == "hello there\n"
      let ambiguous = edit.perform("c3", "edit_file", "{\"path\":\"note.txt\",\"old_string\":\"e\",\"new_string\":\"E\"}")?
      assert !ambiguous.success
      assert "\"old_string_ambiguous\"" in ambiguous.result.text
      let missing = edit.perform("c4", "edit_file", "{\"path\":\"note.txt\",\"old_string\":\"absent\",\"new_string\":\"x\"}")?
      assert !missing.success
      assert "\"old_string_missing\"" in missing.result.text
      let escape = edit.perform("c5", "edit_file", "{\"path\":\"../outside\",\"old_string\":\"a\",\"new_string\":\"b\"}")?
      assert !escape.success
      assert "\"invalid_path\"" in escape.result.text
      let bad = edit.perform("c6", "edit_file", "not-json")?
      assert !bad.success
      assert "\"invalid_json\"" in bad.result.text
    }
  }
}

test shell_runs_and_reports_bounded_output {
  tempdir dir {
    cd (dir) {
      let ok = shell.perform("s1", "shell", "{\"action\":\"run\",\"command\":\"printf 'out'; printf 'err' >&2; exit 0\"}")?
      assert ok.success
      let body = json.decode(ok.result.text)?.require(ShellPayload)?
      assert body.exit_code == 0 and body.stdout == "out" and body.stderr == "err" and !body.truncated
      let failing = shell.perform("s2", "shell", "{\"action\":\"run\",\"command\":\"exit 7\"}")?
      assert !failing.success
      assert json.decode(failing.result.text)?.require(ShellPayload)?.exit_code == 7
      let stopped = shell.perform("s3", "shell", "{\"action\":\"stop\",\"command\":\"true\"}")?
      assert !stopped.success
      assert "\"unsupported_action\"" in stopped.result.text
      let empty = shell.perform("s4", "shell", "{\"action\":\"run\",\"command\":\"   \"}")?
      assert !empty.success
      let extra = shell.perform("s5", "shell", "{\"action\":\"run\",\"command\":\"true\",\"tty\":true}")?
      assert !extra.success
      assert "\"unexpected_argument\"" in extra.result.text
    }
  }
}

test shell_cancel_kills_the_running_process_tree {
  tempdir dir {
    cd (dir) {
      let cancel = dir / "cancel"
      let script = f"#!/bin/sh\n/bin/sh -c 'echo $$ > {dir}/grandchild.pid; sleep 300' &\nprintf 'ready' > {dir}/ready\nsleep 300\n"
      (dir / "tree.sh").write(script, mode: 0o700)
      let command = f"{{\"action\": \"run\", \"command\": \"{dir}/tree.sh\", \"timeout_ms\": 20000}}"
      let jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          let watch = shell.Cancel(cancel:, deadline: null, global_cancel: null)
          let job = shell.perform("c1", "shell", command, watch)?
          json.encode({success: job.success, text: job.result.text})?
        } else {
          var tries = 0
          while tries < 400 {
            break when (dir / "grandchild.pid").exists() ?? false
            time.sleep(10ms)
            tries += 1
          }
          cancel.write("now")
          "cancel-written"
        }
      }
      let _ = cancel
      let outcome: Map[Any] = json.decode(jobs[0])?.require()?
      assert outcome.get("success")? == false
      assert "\"cancelled\"" in (outcome.get("text")?.require(Str) ?? "")
      assert jobs[1] == "cancel-written"
      let pid_text = (dir / "grandchild.pid").read_text()?.trim()
      assert !pid_text.is_empty()
      let pid = pid_text as Int
      var left = 0
      var alive = true
      while left < 100 {
        match process.kill(pid, signal: "0") {
          Ok(_) => { time.sleep(10ms); left += 1 }
          Err(_) => { alive = false; break }
        }
      }
      if alive {
        let _ = process.kill(pid, signal: "KILL")
      }
      assert !alive
    }
  }
}
