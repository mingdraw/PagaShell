use super::Drive;
use ironrdp::core::{impl_as_any, ReadCursor};
use ironrdp::pdu::{decode_err, encode_err, pdu_other_err, PduResult};
use ironrdp::svc::SvcMessage;
use ironrdp_rdpdr::pdu::efs::{
    AnyIoCtlCode, DecodedDeviceControlRequest, DeviceControlRequest, DeviceCreateResponse,
    DeviceIoRequest, DeviceIoResponse, Information, MajorFunction, NtStatus,
    ServerDeviceAnnounceResponse, ServerDriveIoRequest,
};
use ironrdp_rdpdr::pdu::esc::{ScardCall, ScardIoCtlCode};
use ironrdp_rdpdr::pdu::{RdpdrPdu, SharedHeader};
use ironrdp_rdpdr::RdpdrBackend;
use ironrdp_rdpdr_native::backend::NixRdpdrBackend;
use std::collections::{HashMap, HashSet};
use std::{fs, path::Path};

#[derive(Debug)]
pub(super) struct DriveBackend {
    drives: HashMap<u32, NixRdpdrBackend>,
    open_handles: HashSet<(u32, u32)>,
    handle_limit: usize,
}

impl_as_any!(DriveBackend);

impl DriveBackend {
    pub(super) fn new(drives: &[Drive<'_>]) -> Option<Self> {
        let mut roots = HashMap::with_capacity(drives.len());
        for (id, mapping) in drives {
            let path = &mapping.local_path;
            if !Path::new(path).is_absolute() || !fs::symlink_metadata(path).ok()?.is_dir() {
                return None;
            }
            fs::read_dir(path).ok()?;
            roots.insert(*id, NixRdpdrBackend::new(path.clone()));
        }
        Some(Self {
            drives: roots,
            open_handles: HashSet::new(),
            handle_limit: handle_limit(),
        })
    }

    fn backend(&mut self, id: u32) -> PduResult<&mut NixRdpdrBackend> {
        self.drives
            .get_mut(&id)
            .ok_or_else(|| pdu_other_err!("RDPDR device is not mapped"))
    }
}

// Keep one session budget even though each Unix root has its own backend limit.
fn handle_limit() -> usize {
    let mut limit = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    // SAFETY: limit points to writable storage for getrlimit's result.
    if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut limit) } == 0 {
        usize::try_from(limit.rlim_cur / 4)
            .unwrap_or(usize::MAX)
            .min(1024)
    } else {
        64
    }
}

impl RdpdrBackend for DriveBackend {
    fn reset(&mut self) -> PduResult<()> {
        for backend in self.drives.values_mut() {
            backend.reset()?;
        }
        self.open_handles.clear();
        Ok(())
    }

    fn restore_drive(&mut self, device_id: u32) -> PduResult<()> {
        self.backend(device_id)?.restore_drive(device_id)
    }

    fn handle_server_device_announce_response(
        &mut self,
        response: ServerDeviceAnnounceResponse,
    ) -> PduResult<()> {
        if let Some(backend) = self.drives.get_mut(&response.device_id) {
            backend.handle_server_device_announce_response(response)?;
        }
        Ok(())
    }

    fn handle_scard_call(
        &mut self,
        _request: DeviceControlRequest<ScardIoCtlCode>,
        _call: ScardCall,
    ) -> PduResult<Vec<SvcMessage>> {
        Ok(Vec::new()) // This backend only announces file system devices.
    }

    fn handle_drive_device_control(
        &mut self,
        request: DecodedDeviceControlRequest<AnyIoCtlCode>,
    ) -> PduResult<Vec<SvcMessage>> {
        self.backend(request.request.header.device_id)?
            .handle_drive_device_control(request)
    }

    fn handle_drive_io_request(
        &mut self,
        request: ServerDriveIoRequest,
    ) -> PduResult<Vec<SvcMessage>> {
        let header = request_header(&request);
        let device_id = header.device_id;
        let file_id = header.file_id;
        let create = header.major_function == MajorFunction::Create;
        let close = header.major_function == MajorFunction::Close;
        if create && self.open_handles.len() >= self.handle_limit {
            return Ok(vec![RdpdrPdu::DeviceCreateResponse(DeviceCreateResponse {
                device_io_reply: DeviceIoResponse::new(
                    header.clone(),
                    NtStatus::INSUFFICIENT_RESOURCES,
                ),
                file_id: 0,
                information: Information::empty(),
            })
            .into()]);
        }
        let replies = self.backend(device_id)?.handle_drive_io_request(request)?;
        if close {
            self.open_handles.remove(&(device_id, file_id));
        }
        if create {
            let bytes = replies
                .first()
                .ok_or_else(|| pdu_other_err!("RDPDR create response missing"))?
                .encode_unframed_pdu()
                .map_err(|error| encode_err!(error))?;
            let mut body = ReadCursor::new(&bytes);
            SharedHeader::decode(&mut body).map_err(|error| decode_err!(error))?;
            let io_reply =
                DeviceIoResponse::decode(&mut body).map_err(|error| decode_err!(error))?;
            if io_reply.io_status == NtStatus::SUCCESS {
                let response = DeviceCreateResponse::decode(io_reply, &mut body)
                    .map_err(|error| decode_err!(error))?;
                self.open_handles.insert((device_id, response.file_id));
            }
        }
        Ok(replies)
    }
}

// File IDs can overlap across roots, so dispatch by device ID for every IRP.
fn request_header(request: &ServerDriveIoRequest) -> &DeviceIoRequest {
    use ServerDriveIoRequest::*;
    match request {
        ServerCreateDriveRequest(request) => &request.device_io_request,
        ServerDriveQueryInformationRequest(request) => &request.device_io_request,
        DeviceCloseRequest(request) => &request.device_io_request,
        ServerDriveQueryDirectoryRequest(request) => &request.device_io_request,
        ServerDriveNotifyChangeDirectoryRequest(request) => &request.device_io_request,
        ServerDriveQueryVolumeInformationRequest(request) => &request.device_io_request,
        DeviceControlRequest(request) => &request.header,
        DeviceReadRequest(request) => &request.device_io_request,
        DeviceWriteRequest(request) => &request.device_io_request,
        DeviceFlushBuffersRequest(request) => &request.device_io_request,
        ServerDriveSetInformationRequest(request) => &request.device_io_request,
        ServerDriveLockControlRequest(request) => &request.device_io_request,
        ServerDriveQuerySecurityRequest(request) => &request.device_io_request,
        ServerDriveSetSecurityRequest(request) => &request.device_io_request,
    }
}
