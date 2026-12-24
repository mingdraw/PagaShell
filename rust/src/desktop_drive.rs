use crate::api::desktop::DesktopDriveMapping;
use anyhow::{anyhow, Result};
use ironrdp::connector::ClientConnector;
use ironrdp_rdpdr::{Rdpdr, RdpdrBackend};
use ironrdp_rdpsnd::client::{NoopRdpsndBackend, Rdpsnd};
use std::collections::HashSet;

#[cfg(any(target_os = "macos", target_os = "linux"))]
mod unix;

const MAX_DRIVES: usize = 16;
const UNAVAILABLE: &str = "RDP 磁盘映射文件夹不可用，请在服务高级选项中重新选择";

type Drive<'a> = (u32, &'a DesktopDriveMapping);

/// Attach after certificate confirmation, before the GCC channel list is sent.
pub(crate) fn attach(
    connector: &mut ClientConnector,
    mappings: &[DesktopDriveMapping],
) -> Result<()> {
    if mappings.is_empty() {
        return Ok(());
    }
    let mut names = HashSet::new();
    if mappings.len() > MAX_DRIVES
        || mappings.iter().any(|mapping| {
            let name = &mapping.name;
            name.is_empty()
                || name.encode_utf16().count() > 255
                || name.ends_with([' ', '.'])
                || name
                    .chars()
                    .any(|c| c <= '\u{1f}' || "<>:\"/\\|?*".contains(c))
                || !names.insert(name.to_lowercase())
        })
    {
        return Err(anyhow!(UNAVAILABLE));
    }
    let drives: Vec<Drive<'_>> = (1..).zip(mappings).collect();
    let backend = open_backend(&drives).ok_or_else(|| anyhow!(UNAVAILABLE))?;
    connector.attach_static_channel(
        Rdpdr::new(backend, "PagaShell".to_owned()).with_drives(Some(
            drives
                .iter()
                .map(|(id, mapping)| (*id, mapping.name.clone()))
                .collect(),
        )),
    );
    // Windows expects RDPSND alongside RDPDR. Only use the empty-format
    // placeholder when playback is disabled. The real channel is attached
    // with the audio DVCs whether or not there are drives.
    if connector.config.audio_playback_mode() != ironrdp::connector::AudioPlaybackMode::Client {
        connector.attach_static_channel(Rdpsnd::new(Box::new(NoopRdpsndBackend)));
    }
    Ok(())
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn open_backend(drives: &[Drive<'_>]) -> Option<Box<dyn RdpdrBackend>> {
    Some(Box::new(unix::DriveBackend::new(drives)?))
}

#[cfg(windows)]
fn open_backend(drives: &[Drive<'_>]) -> Option<Box<dyn RdpdrBackend>> {
    use ironrdp_rdpdr::RdpdrBackendFactory;
    use ironrdp_rdpdr_native::{RedirectedDrive, WindowsRdpdrBackendFactory};

    let configured = drives
        .iter()
        .map(|(id, mapping)| {
            RedirectedDrive::new(
                *id,
                mapping.name.as_str(),
                mapping.local_path.as_str(),
                false,
            )
        })
        .collect::<Result<Vec<_>, _>>()
        .ok()?;
    let (backend, announced) = WindowsRdpdrBackendFactory::from_drives(configured)
        .ok()?
        .build_rdpdr_backend()
        .ok()?
        .into_parts();
    (announced.len() == drives.len()).then_some(backend)
}

#[cfg(not(any(windows, target_os = "macos", target_os = "linux")))]
fn open_backend(_drives: &[Drive<'_>]) -> Option<Box<dyn RdpdrBackend>> {
    None
}

#[cfg(all(test, any(windows, target_os = "macos", target_os = "linux")))]
mod tests {
    use super::*;
    use ironrdp::core::ReadCursor;
    use ironrdp::svc::{SvcMessage, SvcProcessor};
    use ironrdp_rdpdr::pdu::efs::{
        ClientDeviceListAnnounce, CreateDisposition, CreateOptions, DesiredAccess,
        DeviceCreateResponse, DeviceIoResponse, DeviceReadResponse, DeviceWriteResponse, NtStatus,
    };
    use ironrdp_rdpdr::server::{NoopRdpdrServerBackend, RdpdrServer};
    use std::fs;

    fn connector() -> ClientConnector {
        ClientConnector::new(crate::rdp::config(), "127.0.0.1:0".parse().unwrap())
    }

    fn relay(processor: &mut impl SvcProcessor, messages: Vec<SvcMessage>) -> Vec<SvcMessage> {
        messages
            .into_iter()
            .flat_map(|message| {
                processor
                    .process(&message.encode_unframed_pdu().unwrap())
                    .unwrap()
            })
            .collect()
    }

    fn complete(client: &mut Rdpdr, server: &mut RdpdrServer, request: Vec<SvcMessage>) -> Vec<u8> {
        let response = relay(client, request);
        assert_eq!(response.len(), 1);
        let data = response[0].encode_unframed_pdu().unwrap();
        assert!(relay(server, response).is_empty());
        data
    }

    fn create(
        client: &mut Rdpdr,
        server: &mut RdpdrServer,
        device_id: u32,
        path: &str,
        access: DesiredAccess,
        disposition: CreateDisposition,
    ) -> DeviceCreateResponse {
        let request = server
            .drive_create(
                device_id,
                path,
                access,
                disposition,
                CreateOptions::FILE_NON_DIRECTORY_FILE,
            )
            .unwrap();
        let bytes = complete(client, server, request);
        let mut body = ReadCursor::new(&bytes[4..]); // skip the shared RDPDR header
        let reply = DeviceIoResponse::decode(&mut body).unwrap();
        DeviceCreateResponse::decode(reply, &mut body).unwrap()
    }

    #[test]
    fn desktop_drive_does_not_announce_channels_without_an_accessible_folder() {
        let mut connector = connector();
        attach(&mut connector, &[]).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let missing = dir.path().join("missing");
        let make_mapping = |name: &str, path: &str| DesktopDriveMapping {
            name: name.to_owned(),
            local_path: path.to_owned(),
        };
        let valid = dir.path().to_str().unwrap();
        assert!(attach(
            &mut connector,
            &[
                make_mapping("Existing", valid),
                make_mapping("Missing", missing.to_str().unwrap()),
            ]
        )
        .is_err());
        assert!(attach(
            &mut connector,
            &[
                make_mapping("Existing", valid),
                make_mapping("existing", valid),
            ]
        )
        .is_err());
        assert!(connector.get_static_channel_processor::<Rdpdr>().is_none());
        assert!(connector.get_static_channel_processor::<Rdpsnd>().is_none());
    }

    #[test]
    fn desktop_drive_exchanges_files_in_two_separate_named_folders() {
        let dir = tempfile::tempdir().unwrap();
        let first_parent = dir.path().join("first");
        let first = first_parent.join("交换");
        let second = dir.path().join("second").join("交换");
        fs::create_dir_all(&first).unwrap();
        fs::create_dir_all(&second).unwrap();
        fs::write(first.join("本机.txt"), b"first").unwrap();
        fs::write(second.join("本机.txt"), b"other").unwrap();
        let outside = first_parent.join("outside.txt");
        fs::write(&outside, b"outside data").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(&outside, first.join("link.txt")).unwrap();

        let mut connector = connector();
        attach(
            &mut connector,
            &[
                DesktopDriveMapping {
                    name: "交换".to_owned(),
                    local_path: first.to_str().unwrap().to_owned(),
                },
                DesktopDriveMapping {
                    name: "交换(2)".to_owned(),
                    local_path: second.to_str().unwrap().to_owned(),
                },
            ],
        )
        .unwrap();
        assert!(connector.get_static_channel_processor::<Rdpsnd>().is_some());
        let client = connector
            .get_static_channel_processor_mut::<Rdpdr>()
            .unwrap();
        let mut server = RdpdrServer::new(Box::new(NoopRdpdrServerBackend));
        let mut messages = server.start().unwrap();
        let mut announced = Vec::new();
        for _ in 0..8 {
            if messages.is_empty() {
                break;
            }
            let replies = relay(client, messages);
            for reply in &replies {
                let bytes = reply.encode_unframed_pdu().unwrap();
                if bytes.starts_with(&[0x72, 0x44, 0x41, 0x44]) {
                    let list = ClientDeviceListAnnounce::decode(&mut ReadCursor::new(&bytes[4..]))
                        .unwrap();
                    for device in list.device_list {
                        let name =
                            std::str::from_utf8(device.device_data().strip_suffix(&[0]).unwrap())
                                .unwrap();
                        announced.push((device.device_id(), name.to_owned()));
                    }
                }
            }
            messages = relay(&mut server, replies);
        }
        assert!(messages.is_empty());
        assert_eq!(
            announced,
            [(1, "交换".to_owned()), (2, "交换(2)".to_owned())]
        );

        let left = create(
            client,
            &mut server,
            1,
            r"\本机.txt",
            DesiredAccess::GENERIC_READ,
            CreateDisposition::FILE_OPEN,
        );
        let right = create(
            client,
            &mut server,
            2,
            r"\本机.txt",
            DesiredAccess::GENERIC_READ,
            CreateDisposition::FILE_OPEN,
        );
        for (opened, expected) in [(left, b"first"), (right, b"other")] {
            assert_eq!(opened.device_io_reply.io_status, NtStatus::SUCCESS);
            let read = server
                .drive_read(opened.device_io_reply.device_id, opened.file_id, 5, 0)
                .unwrap();
            let bytes = complete(client, &mut server, read);
            let mut body = ReadCursor::new(&bytes[4..]);
            let reply = DeviceIoResponse::decode(&mut body).unwrap();
            assert_eq!(reply.io_status, NtStatus::SUCCESS);
            assert_eq!(
                DeviceReadResponse::decode(reply, &mut body)
                    .unwrap()
                    .read_data,
                expected
            );
        }

        let output = create(
            client,
            &mut server,
            2,
            r"\远端.txt",
            DesiredAccess::GENERIC_WRITE,
            CreateDisposition::FILE_CREATE,
        );
        assert_eq!(output.device_io_reply.io_status, NtStatus::SUCCESS);
        let write = server
            .drive_write(2, output.file_id, b"remote data".to_vec(), 0)
            .unwrap();
        let bytes = complete(client, &mut server, write);
        let mut body = ReadCursor::new(&bytes[4..]);
        let reply = DeviceIoResponse::decode(&mut body).unwrap();
        assert_eq!(reply.io_status, NtStatus::SUCCESS);
        assert_eq!(
            DeviceWriteResponse::decode(reply, &mut body)
                .unwrap()
                .length,
            11
        );
        let close = server.drive_close(2, output.file_id).unwrap();
        complete(client, &mut server, close);
        assert_eq!(fs::read(second.join("远端.txt")).unwrap(), b"remote data");
        assert!(!first.join("远端.txt").exists());

        let blocked = create(
            client,
            &mut server,
            1,
            r"\..\outside.txt",
            DesiredAccess::GENERIC_READ,
            CreateDisposition::FILE_OPEN,
        );
        assert_ne!(blocked.device_io_reply.io_status, NtStatus::SUCCESS);
        #[cfg(unix)]
        {
            let blocked = create(
                client,
                &mut server,
                1,
                r"\link.txt",
                DesiredAccess::GENERIC_READ,
                CreateDisposition::FILE_OPEN,
            );
            assert_ne!(blocked.device_io_reply.io_status, NtStatus::SUCCESS);
        }
    }
}
