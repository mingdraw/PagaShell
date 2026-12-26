part of 'agent_controller.dart';

class AgentFileChangeProposal {
  AgentFileChangeProposal._({
    required this.target,
    required this.path,
    required this.purpose,
    required this.diff,
    required this.originalSha256,
    required this._content,
    required this.createIfMissing,
    required this.createParentDirs,
    required this.useSudo,
    required this.validationCommand,
    required this.generation,
  });

  final Session target;
  final String path, purpose;
  final UnifiedDiff diff;
  final String? originalSha256, validationCommand;
  final bool createIfMissing, createParentDirs, useSudo;
  final int generation;
  final _decision = Completer<bool>();
  String? _content;
  String? _appliedSha256;
  final state = AgentFileChangeState.pending.obs;
  final working = false.obs;
  final backupPath = RxnString();
  final validationOutput = RxnString();
  final validationPassed = RxnBool();
  final sudoPasswordRequired = false.obs;
  final error = RxnString();
  bool get createsFile => originalSha256 == null;
  late final String diffPreview = diff.toText(path, maxChars: 256 * 1024);
  late final String _archiveDiff = diff.toText(path);
  String get terminalFallback => 'sudoedit -- ${quotePosixPath(path)}';
  AgentArchivedFileChange? _archivedCache;

  void _invalidateArchive() => _archivedCache = null;

  AgentArchivedFileChange _archive() =>
      _archivedCache ??= AgentArchivedFileChange(
        path: path,
        purpose: purpose,
        target: target.title,
        diffText: _archiveDiff,
        addedLines: diff.added,
        removedLines: diff.removed,
        backupPath: backupPath.value,
        createdNew: createsFile,
        usedSudo: useSudo,
        validationOutput: validationOutput.value,
        validationPassed: validationPassed.value,
        state: state.value == AgentFileChangeState.pending
            ? AgentFileChangeState.unavailable
            : state.value,
        error: error.value,
      );
}

extension _AgentFileOperations on AgentController {
  Future<RemoteTextSnapshot?> _readFileSnapshot(
    RemoteFileOpsSource source,
    Session target,
    String path, {
    required bool sudo,
    required AgentAccessMode mode,
    required int generation,
  }) async {
    AgentCommandProposal? review;
    if (sudo) {
      review = AgentCommandProposal(
        command: 'sudo -n -- cat -- ${quotePosixPath(path)}',
        purpose: '以 sudo 读取远程文件',
        target: target,
        generation: generation,
        executionMode: AgentCommandExecutionMode.exec,
        isStructuredRead: true,
      );
      if (!await _reviewCommand(
        review,
        auto: mode != AgentAccessMode.requestApproval,
      )) {
        return null;
      }
    }
    if (!_live(generation) || _boundSession(target) == null) return null;
    review?.running.value = true;
    try {
      final snapshot = await source.readRemoteText(path, useSudo: sudo);
      review?.exitCode.value = 0;
      return snapshot;
    } on RemoteFileOpsException catch (error) {
      review?.sudoPasswordRequired.value = error.isSudoPasswordRequired;
      review?.error.value = describeRemoteFileError(error.error);
      rethrow;
    } finally {
      if (review != null) {
        review.running.value = false;
        review._invalidateArchive();
        if (entries.any((entry) => identical(entry.command, review))) {
          _saveConversation(deferred: true);
        }
      }
    }
  }

  Future<String> _readFileTool(
    AgentToolCall call,
    Session target,
    int generation,
    AgentAccessMode mode,
  ) async {
    final path = call.arguments['path'];
    if (!isValidAgentPath(path)) return 'An absolute file path is required.';
    final concretePath = path! as String;
    final source = _boundSession(target)?.engineSession;
    if (source is! RemoteFileOpsSource) {
      return 'Remote configuration reading is unsupported.';
    }
    try {
      final file = await _readFileSnapshot(
        source as RemoteFileOpsSource,
        target,
        concretePath,
        sudo: call.arguments['use_sudo'] == true,
        mode: mode,
        generation: generation,
      );
      if (file == null || !_live(generation)) {
        return 'File read declined or cancelled.';
      }
      return jsonEncode(
        formatRemoteFilePage(
          target.id,
          concretePath,
          file,
          startLine: call.arguments['start_line'],
          maxLines: call.arguments['max_lines'],
        ),
      );
    } on RemoteFileOpsException catch (error) {
      return encodeRemoteFileToolError(error, concretePath);
    }
  }

  Future<String> _editFileTool(
    AgentToolCall call,
    Session target,
    int generation,
    AgentAccessMode mode,
  ) async {
    final edit = RemoteFileEdit.parse(call.arguments);
    if (edit == null) {
      return 'Invalid edit parameters. Supply an absolute path, purpose, either content or exact edits, and only a supported validation command. Nothing written.';
    }
    final path = edit.path;
    final source = _boundSession(target)?.engineSession;
    if (source is! RemoteFileOpsSource) {
      return 'Remote configuration editing is unsupported.';
    }
    if (edit.validation != null && source is! SshExecSource) {
      return 'Validation is not available on this connection. Nothing written.';
    }
    final files = source as RemoteFileOpsSource;
    if (edit.parents && !edit.create) {
      return 'Parent directories can only be created with create_if_missing.';
    }
    final RemoteTextSnapshot? original;
    final (String, UnifiedDiff)? change;
    try {
      original = await edit.readOriginal((elevated) async {
        if (!_live(generation) || _boundSession(target) == null) return null;
        return _readFileSnapshot(
          files,
          target,
          path,
          sudo: elevated,
          mode: mode,
          generation: generation,
        );
      });
      if (!_live(generation) || _boundSession(target) == null) {
        return _missingSshTarget;
      }
      change = edit.prepare(original?.text);
    } on InvalidRemoteEdit catch (error) {
      return error.message;
    } on RemoteFileOpsException catch (error) {
      return encodeRemoteFileToolError(error, path);
    }
    if (change == null) {
      return 'File already matches the proposed configuration. Nothing written.';
    }
    final (updated, diff) = change;
    final proposal = AgentFileChangeProposal._(
      target: target,
      path: path,
      purpose: scrubAgentOutput(edit.purpose),
      diff: diff,
      originalSha256: original?.sha256,
      content: updated,
      createIfMissing: edit.create,
      createParentDirs: edit.parents,
      useSudo: edit.sudo,
      validationCommand: edit.validation,
      generation: generation,
    );
    if (!await _reviewFile(proposal)) {
      return 'File change declined or target no longer available. Nothing written.';
    }
    final suffix = generateRemoteBackupSuffix();
    try {
      if (!_live(generation) || _boundSession(target) == null) {
        proposal.state.value = AgentFileChangeState.unavailable;
        return _missingSshTarget;
      }
      final result = await _writeReviewedFile(
        proposal,
        () => files.writeRemoteText(
          path,
          proposal._content!,
          expectedSha256: original?.sha256,
          createIfMissing: edit.create,
          createParentDirs: edit.parents,
          backupSuffix: suffix,
          useSudo: edit.sudo,
        ),
      );
      if (proposal.validationCommand case final command?
          when _live(generation) && _boundSession(target) != null) {
        final checked = await _collectExec(
          source as SshExecSource,
          command,
          30,
        );
        proposal.validationOutput.value = checked.validationOutput;
        proposal.validationPassed.value = checked.success;
      }
      return jsonEncode({
        'session_id': target.id,
        'path': path,
        'applied': true,
        'backupPath': result.backupPath,
        'sha256': result.sha256,
        'createdNew': result.createdNew,
        'addedLines': diff.added,
        'removedLines': diff.removed,
        'validationPassed': proposal.validationPassed.value,
        'validationOutput': proposal.validationOutput.value,
        if (proposal.validationPassed.value == false) 'note': 'Validation did not pass. Do not reload the service; the user can roll the file back from the card.',
      });
    } on RemoteFileOpsException catch (error) {
      return encodeRemoteFileToolError(error, path);
    } on Object {
      return encodeRemoteFileToolError(
        const RemoteFileOpsException(RemoteFileError.outcomeUnknown),
        path,
      );
    } finally {
      _finishFileReview(proposal);
    }
  }

  Future<RemoteWriteResult> _writeReviewedFile(
    AgentFileChangeProposal proposal,
    Future<RemoteWriteResult> Function() commit,
  ) async {
    try {
      final result = await commit();
      proposal.backupPath.value = result.backupPath;
      proposal._appliedSha256 = result.sha256;
      proposal.state.value = AgentFileChangeState.applied;
      return result;
    } on RemoteCodeFailure {
      proposal.state.value = AgentFileChangeState.unavailable;
      rethrow;
    } on Object catch (error) {
      final failure = error is RemoteFileOpsException
          ? error
          : const RemoteFileOpsException(RemoteFileError.outcomeUnknown);
      proposal.state.value = AgentFileChangeState.failed;
      proposal.error.value = describeRemoteFileError(failure.error);
      proposal.sudoPasswordRequired.value = failure.isSudoPasswordRequired;
      rethrow;
    }
  }

  void _finishFileReview(AgentFileChangeProposal proposal) {
    proposal.working.value = false;
    proposal._content = null;
    proposal._invalidateArchive();
    _saveFileCard(proposal);
  }

  Future<bool> _reviewFile(AgentFileChangeProposal proposal) async {
    final generation = proposal.generation;
    if (!_live(generation) || _boundSession(proposal.target) == null) {
      return false;
    }
    _addEntry(
      AgentEntry(
        AgentEntryKind.fileChange,
        proposal.purpose,
        fileChange: proposal,
      ),
    );
    if (_live(generation)) {
      _setActivity(AgentActivityPhase.waitingForConfirmation);
    }
    final accepted = await proposal._decision.future;
    if (!accepted ||
        !_live(generation) ||
        _boundSession(proposal.target) == null) {
      if (_live(generation)) _setActivity(AgentActivityPhase.thinking);
      if (proposal.state.value == AgentFileChangeState.pending) {
        proposal.state.value = AgentFileChangeState.unavailable;
      }
      proposal.working.value = false;
      proposal._content = null;
      proposal._invalidateArchive();
      return false;
    }
    _setActivity(AgentActivityPhase.executingCommand, detail: '正在应用远程配置');
    return true;
  }

  bool _ownsFileCard(AgentFileChangeProposal proposal) =>
      entries.any((entry) => identical(entry.fileChange, proposal));

  void _saveFileCard(AgentFileChangeProposal proposal) {
    if (_ownsFileCard(proposal)) _saveConversation();
  }

  bool _canApplyFileChange(AgentFileChangeProposal proposal) =>
      _live(proposal.generation) &&
      !proposal._decision.isCompleted &&
      _ownsFileCard(proposal) &&
      _boundSession(proposal.target) != null;

  bool _approveFileChange(AgentFileChangeProposal proposal) {
    if (!_canApplyFileChange(proposal)) return false;
    proposal._decision.complete(true);
    proposal.working.value = true;
    return true;
  }

  void _rejectFileChange(AgentFileChangeProposal proposal) {
    if (proposal._decision.isCompleted) return;
    proposal.state.value = AgentFileChangeState.rejected;
    proposal._content = null;
    proposal._invalidateArchive();
    proposal._decision.complete(false);
    _saveFileCard(proposal);
  }

  bool _canRollbackFileChange(AgentFileChangeProposal proposal) =>
      !isClosed &&
      _ownsFileCard(proposal) &&
      !proposal.working.value &&
      proposal.state.value == AgentFileChangeState.applied &&
      proposal._appliedSha256 != null &&
      _boundSession(proposal.target) != null;

  Future<bool> _rollbackFileChange(AgentFileChangeProposal proposal) async {
    if (!_canRollbackFileChange(proposal)) return false;
    final source = _boundSession(proposal.target)?.engineSession;
    if (source is! RemoteFileOpsSource) return false;
    proposal.working.value = true;
    proposal.error.value = null;
    try {
      if (!_ownsFileCard(proposal) || _boundSession(proposal.target) == null) {
        return false;
      }
      await (source as RemoteFileOpsSource).restoreRemoteBackup(
        proposal.path,
        backupPath: proposal.backupPath.value,
        currentSha256: proposal._appliedSha256!,
        backupSha256: proposal.originalSha256,
        useSudo: proposal.useSudo,
      );
      proposal.state.value = AgentFileChangeState.rolledBack;
      return true;
    } on RemoteFileOpsException catch (error) {
      proposal.sudoPasswordRequired.value = error.isSudoPasswordRequired;
      proposal.error.value = describeRemoteFileError(error.error);
      return false;
    } on Object {
      proposal.error.value = describeRemoteFileError(
        RemoteFileError.outcomeUnknown,
      );
      return false;
    } finally {
      _remoteCode?.invalidate();
      proposal.working.value = false;
      proposal._invalidateArchive();
      _saveFileCard(proposal);
    }
  }
}
