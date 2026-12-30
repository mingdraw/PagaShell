//! Publish a verified relay in the same remote directory. Never remove a
//! user's destination to emulate atomic replacement on an older SFTP server.
use super::*;

pub(super) struct Publication {
    pub(super) temp: String,
    replace: bool,
    original: std::sync::OnceLock<FileAttributes>,
    pub(super) attempted: bool,
}

fn unchanged(a: &FileAttributes, b: &FileAttributes) -> bool {
    !remote_changed(a, b) && a.permissions == b.permissions && a.uid == b.uid && a.gid == b.gid
}

impl Publication {
    pub(super) fn new(path: &str, replace: bool) -> Result<Self> {
        let parent = path.rfind('/').map_or("", |at| &path[..=at]);
        let mut nonce = [0; 16];
        getrandom::fill(&mut nonce).map_err(|_| anyhow!("无法创建远程临时文件"))?;
        Ok(Self {
            temp: format!("{parent}.pagashell-{}.part", hex::encode(nonce)),
            replace,
            original: Default::default(),
            attempted: false,
        })
    }

    pub(super) async fn check(
        &self,
        dst: &TransferSftp,
        path: &str,
        cancel: &CancellationToken,
    ) -> Result<()> {
        anyhow::ensure!(
            !self.replace || dst.posix_rename,
            "目标服务不支持安全覆盖，请使用新文件名"
        );
        match transfer_io(cancel, dst.session.lstat(path)).await {
            Ok(meta) if self.replace && meta.attrs.file_type().is_file() => {
                let original = self.original.get_or_init(|| meta.attrs.clone());
                anyhow::ensure!(unchanged(original, &meta.attrs), resume_mismatch());
                Ok(())
            }
            Err(error) if is_missing_remote_file(&error) && !self.replace => Ok(()),
            Err(error) if !is_missing_remote_file(&error) => {
                Err(error).context("读取目标文件信息失败")
            }
            _ => Err(resume_mismatch()),
        }
    }

    // Check the handle itself. A path lookup may already refer to another
    // file. An incomplete copy must be private, even on a permissive server.
    pub(super) async fn opened(&self, file: &File<'_>, cancel: &CancellationToken) -> Result<()> {
        let attrs = Self::metadata(file, cancel).await?;
        anyhow::ensure!(
            attrs.size == file.initial.size && attrs.permissions.is_some_and(|m| m & 0o7077 == 0),
            "无法确认远程临时文件权限，请检查目标目录"
        );
        if let Some(old) = self.original.get() {
            anyhow::ensure!(
                (old.uid, old.gid) == (attrs.uid, attrs.gid)
                    && old.permissions.is_some_and(|m| m & 0o7000 == 0),
                "目标服务不支持安全覆盖，请使用新文件名"
            );
        }
        Ok(())
    }

    async fn metadata(file: &File<'_>, cancel: &CancellationToken) -> Result<FileAttributes> {
        let attrs = transfer_io(cancel, file.transport.session.fstat(&file.handle))
            .await
            .context("读取目标文件信息失败")?
            .attrs;
        anyhow::ensure!(attrs.file_type().is_file(), resume_mismatch());
        Ok(attrs)
    }

    pub(super) async fn verified(
        &self,
        file: &File<'_>,
        total: u64,
        cancel: &CancellationToken,
    ) -> Result<FileAttributes> {
        let mut attrs = Self::metadata(file, cancel).await?;
        anyhow::ensure!(attrs.size == Some(total), "目标文件大小不一致，传输未完成");
        anyhow::ensure!(
            attrs.permissions.is_some_and(|m| m & 0o7077 == 0),
            resume_mismatch()
        );
        // Preserve the previous access bits only after all writes have
        // succeeded. Never inherit special bits or change owner/group.
        if let Some(old) = self.original.get() {
            if old.permissions != attrs.permissions {
                let mode = FileAttributes {
                    permissions: old.permissions.map(|m| m & 0o777),
                    ..FileAttributes::empty()
                };
                transfer_io(cancel, file.transport.session.fsetstat(&file.handle, mode))
                    .await
                    .context("目标服务不支持安全覆盖，请使用新文件名")?;
                attrs = Self::metadata(file, cancel).await?;
            }
            anyhow::ensure!(
                attrs.size == Some(total)
                    && attrs.permissions == old.permissions
                    && (attrs.uid, attrs.gid) == (old.uid, old.gid),
                resume_mismatch()
            );
        }
        Ok(attrs)
    }

    pub(super) async fn finish(
        &mut self,
        dst: &TransferSftp,
        path: &str,
        written: &FileAttributes,
        cancel: &CancellationToken,
    ) -> Result<()> {
        let (_, temp) = tokio::try_join!(self.check(dst, path, cancel), async {
            transfer_io(cancel, dst.session.lstat(&self.temp))
                .await
                .context("读取目标文件信息失败")
        })?;
        anyhow::ensure!(unchanged(written, &temp.attrs), resume_mismatch());
        anyhow::ensure!(!cancel.is_cancelled(), "传输已取消");
        // A lost RENAME reply may mean the old name has already been replaced.
        // Never replay it, even on a subsequent manual resume.
        self.attempted = true;
        if self.replace {
            transfer_io(cancel, dst.session.posix_rename(&self.temp, path)).await
        } else {
            transfer_io(cancel, dst.session.rename(&self.temp, path)).await
        }
        // Do not classify this as a retryable network interruption.
        .map_err(|_| anyhow!("请核对目标文件后重新发起传输"))?;
        Ok(())
    }
}
