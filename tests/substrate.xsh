type Delta = {text: Str}

test streamed_event_checkpoint {
  let listener = net.listen("127.0.0.1", 0)?
  tempdir dir {
    let checkpoint = dir / "checkpoint"
    checkpoint.write_atomic("pending")
    let results = [true, false] |> par-map(jobs: 2) { |serve|
      if serve {
        let peer = listener.accept(timeout: 5s)?
        within 5s {
          var request = b""
          while net.parse_request_head(request)? == null {
            let part = peer.recv(1024)?
            assert !part.is_empty() and request.len() < 8192
            request = bytes.concat([request, part])
          }
        }
        peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: {\"text\":\"hi\"}\n\n")
        let _ = listener.accept(timeout: 5s)?
        assert checkpoint.read_text()? == "hi"
        peer.send(b"data: [DONE]\n\n")
      } else {
        let response = net.open({method: "GET", url: f"http://127.0.0.1:{listener.port}/v1", timeout: 5s, max_body_bytes: 256})?
        assert response.status == 200
        var frame = b""
        while frame.len() < 21 {
          let part = response.read(3)?
          assert part != null
          frame = bytes.concat([frame, part])
        }
        assert frame == b"data: {\"text\":\"hi\"}\n\n"
        let event = json.decode(frame[6..19] as Str)?.require(Delta)?
        let lock = dir / "writer"
        let _writer = fs.lock(lock, nonblocking: true, mode: 0o600)?
        assert fs.lock(lock, nonblocking: true) is Err(is WouldBlock)
        checkpoint.write_atomic(event.text)
        let _ = net.connect("127.0.0.1", listener.port)?
        var tail = b""
        while let chunk = response.read(32)? {
          tail = bytes.concat([tail, chunk])
        }
        assert tail == b"data: [DONE]\n\n"
      }
      true
    } |> collect()
    assert results == [true, true]
  }
}
