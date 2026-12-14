use std::time::Duration;

use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    sync::{mpsc, oneshot, watch},
};

use super::{run_frames, telnet::Telnet, LocalTerminal, Renderer, TerminalSize};

pub(super) async fn run(
    stream: TcpStream,
    local: &LocalTerminal,
    input: mpsc::Receiver<Vec<u8>>,
    sizes: watch::Receiver<TerminalSize>,
    renderer: oneshot::Receiver<Renderer>,
) {
    let renderer = tokio::select! {
        _ = local.cancel.cancelled() => return,
        result = tokio::time::timeout(Duration::from_secs(15), renderer) => match result {
            Ok(Ok(renderer)) => renderer,
            _ => return,
        },
    };
    let (output, mut packets) = mpsc::channel(8);
    let (_alive, mut exited) = watch::channel(false);
    #[cfg(unix)]
    let initial = *sizes.borrow();
    let frames = run_frames(
        local,
        renderer,
        &mut packets,
        sizes.clone(),
        &mut exited,
        #[cfg(unix)]
        None,
        #[cfg(unix)]
        initial,
    );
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
    let mut buffer = [0u8; 8192];
    loop {
        let outgoing = tokio::select! {
            data = input.recv() => {
                let Some(data) = data else { break };
                codec.send(&data)
            }
            changed = sizes.changed() => {
                if changed.is_err() { break; }
                codec.resize(*sizes.borrow_and_update())
            }
            result = stream.read(&mut buffer) => {
                let length = result?;
                if length == 0 { break; }
                let data = &buffer[..length];
                let (bytes, reply) = codec.receive(data, *sizes.borrow());
                if !bytes.is_empty() && output.send(bytes).await.is_err() { break; }
                reply
            }
        };
        stream.write_all(&outgoing).await?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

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
