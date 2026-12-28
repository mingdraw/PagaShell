use std::{
    future::poll_fn,
    mem::MaybeUninit,
    pin::Pin,
    task::{ready, Poll},
};

use tokio::{
    io::{AsyncRead, AsyncWriteExt, ReadBuf},
    net::TcpStream,
    sync::{mpsc, oneshot, watch},
};

use super::{telnet::Telnet, LocalTerminal, Renderer, TerminalSize};

pub(super) async fn run(
    stream: TcpStream,
    local: &LocalTerminal,
    input: mpsc::Receiver<Vec<u8>>,
    sizes: watch::Receiver<TerminalSize>,
    renderer: oneshot::Receiver<Renderer>,
) {
    let Some(renderer) = local.wait_renderer(renderer).await else {
        return;
    };
    let (output, mut packets) = mpsc::channel(8);
    let frames = super::run_frames(local, renderer, &mut packets, sizes.clone(), None);
    tokio::pin!(frames);
    tokio::select! {
        _ = &mut frames => (),
        _ = pump(stream, input, sizes, output) => frames.await,
    }
}

async fn pump(
    mut stream: TcpStream,
    mut input: mpsc::Receiver<Vec<u8>>,
    mut sizes: watch::Receiver<TerminalSize>,
    output: mpsc::Sender<Vec<u8>>,
) -> std::io::Result<()> {
    let mut codec = Telnet::new();
    let current_size = sizes.clone();
    // A stalled renderer must not stop keystrokes or NAWS. Keep only the
    // packet that send().await would hold and pause socket reads until sent.
    let mut pending = None;
    loop {
        // Decode in the same poll as the read. Only the initialized bytes are
        // visible, and idle connections don't retain an 8 KiB scratch buffer.
        let read = poll_fn(|cx| {
            let mut scratch = [MaybeUninit::uninit(); 8192];
            let mut buffer = ReadBuf::uninit(&mut scratch);
            let result = ready!(Pin::new(&mut stream).poll_read(cx, &mut buffer));
            Poll::Ready(result.map(|()| match buffer.filled() {
                [] => None,
                data => Some(codec.receive(data, *current_size.borrow())),
            }))
        });
        let outgoing = tokio::select! {
            data = input.recv() => {
                let Some(data) = data else { break };
                codec.send(&data)
            }
            changed = sizes.changed() => {
                if changed.is_err() { break; }
                codec.resize(*sizes.borrow_and_update())
            }
            permit = output.reserve(), if pending.is_some() => {
                let Ok(permit) = permit else { break };
                permit.send(pending.take().unwrap());
                continue;
            }
            packet = read, if pending.is_none() => {
                let Some((bytes, reply)) = packet? else { break };
                if !bytes.is_empty() {
                    match output.try_send(bytes) {
                        Ok(()) => (),
                        Err(mpsc::error::TrySendError::Full(bytes)) => pending = Some(bytes),
                        Err(mpsc::error::TrySendError::Closed(_)) => break,
                    }
                }
                reply
            }
        };
        if let Err(error) = stream.write_all(&outgoing).await {
            // Preserve output already read before the write failed.
            if let Some(bytes) = pending {
                let _ = output.send(bytes).await;
            }
            return Err(error);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncReadExt;

    #[tokio::test]
    async fn display_backpressure_does_not_block_input_or_resize() {
        use tokio::time::{timeout, Duration};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let socket = TcpStream::connect(listener.local_addr().unwrap())
            .await
            .unwrap();
        let (mut peer, _) = listener.accept().await.unwrap();
        let (input, commands) = mpsc::channel(1);
        let (resize, sizes) = watch::channel(TerminalSize { cols: 80, rows: 24 });
        let (output, mut display) = mpsc::channel(1);
        output.send(vec![b'A']).await.unwrap();

        // Negotiate NAWS, then fill the pending display slot before sending a key.
        peer.write_all(&[255, 253, 31, b'B']).await.unwrap();
        let pump = pump(socket, commands, sizes, output);

        let check = async {
            let mut reply = [0; 12];
            peer.read_exact(&mut reply).await.unwrap();
            assert_eq!(reply, [255, 251, 31, 255, 250, 31, 0, 80, 0, 24, 255, 240]);
            input.send(vec![3]).await.unwrap();
            assert_eq!(peer.read_u8().await.unwrap(), 3);
            resize
                .send(TerminalSize {
                    cols: 120,
                    rows: 40,
                })
                .unwrap();
            let mut size = [0; 9];
            peer.read_exact(&mut size).await.unwrap();
            assert_eq!(size, [255, 250, 31, 0, 120, 0, 40, 255, 240]);

            peer.write_all(b"C").await.unwrap();
            peer.shutdown().await.unwrap();
            let mut received = Vec::new();
            while let Some(bytes) = display.recv().await {
                received.extend(bytes);
            }
            assert_eq!(received, b"ABC");
        };
        timeout(Duration::from_secs(3), async {
            tokio::join!(pump, check).0.unwrap();
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn telnet_loopback() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let socket = tokio::net::TcpStream::connect(listener.local_addr().unwrap())
            .await
            .unwrap();
        let (mut peer, _) = listener.accept().await.unwrap();
        let (tx, rx) = mpsc::channel(1);
        let (output, mut display) = mpsc::channel(1);
        let (_resize, size) = watch::channel(TerminalSize { cols: 80, rows: 24 });
        let task = tokio::spawn(pump(socket, rx, size, output));
        peer.write_all(&[255, 251, 1, 65]).await.unwrap();
        assert_eq!(display.recv().await.unwrap(), b"A");
        tx.send(b"test\r".to_vec()).await.unwrap();
        let mut buf = [0u8; 9];
        peer.read_exact(&mut buf).await.unwrap();
        assert_eq!(&buf, b"\xff\xfd\x01test\r\n");
        drop(peer);
        task.await.unwrap().unwrap();
    }
}
