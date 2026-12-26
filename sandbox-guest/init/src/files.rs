//! Moving files between the host and the guest's filesystem (STR-314).
//!
//! A transfer owns its connection, and each direction of it is framed as in
//! [`crate::stream_framing`]. The host sends the bytes of an upload, or
//! nothing. The guest sends a [`TransferReply`] line, followed by the bytes of a
//! download. A download that fails after that line is cut off without an end.
//!
//! Everything here runs with the credentials of the calling process, so the
//! kernel decides which files the caller may touch. An archive is still kept
//! inside the directory it was sent to, because whoever made it need not be
//! whoever is uploading it.

use std::collections::HashMap;
use std::fs::{self, File, Metadata, OpenOptions, Permissions};
use std::io::{self, BufWriter, Read, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};

use crate::protocol::{
    encode_line, Request, TransferErrorCode as Code, TransferFormat as Format, TransferReply,
};
use crate::stream_framing::{ChunkReader, ChunkWriter, MAX_CHUNK_BYTES};

const NEW_FILE_MODE: u32 = 0o644;
const NEW_DIRECTORY_MODE: u32 = 0o755;

/// Why a transfer stopped.
#[derive(Debug)]
pub struct TransferError {
    pub code: Code,
    pub message: String,
}

type Result<T> = std::result::Result<T, TransferError>;

fn fail<T>(code: Code, message: impl Into<String>) -> Result<T> {
    Err(TransferError {
        code,
        message: message.into(),
    })
}

/// Describe a filesystem error at `path`.
fn at(path: &Path) -> impl Fn(io::Error) -> TransferError + '_ {
    move |error| TransferError {
        code: code_for(&error),
        message: format!("{}: {error}", path.display()),
    }
}

fn code_for(error: &io::Error) -> Code {
    match error.kind() {
        io::ErrorKind::NotFound => return Code::NotFound,
        io::ErrorKind::PermissionDenied => return Code::PermissionDenied,
        io::ErrorKind::AlreadyExists => return Code::Conflict,
        _ => {}
    }
    // The other kinds are not nameable on the pinned toolchain, and the tar
    // crate passes on the kind but not the errno.
    match format!("{:?}", error.kind()).as_str() {
        "StorageFull" | "FilesystemQuotaExceeded" | "QuotaExceeded" => Code::NoSpace,
        "ReadOnlyFilesystem" => Code::PermissionDenied,
        "IsADirectory" | "NotADirectory" | "DirectoryNotEmpty" => Code::Conflict,
        _ => Code::Failed,
    }
}

/// Serve one transfer over `connection`, from which `request` has been read,
/// until the host closes it. An error means that the host has not been told how
/// the transfer ended.
pub fn serve<C>(connection: &C, request: Request) -> io::Result<()>
where
    for<'a> &'a C: Read + Write,
{
    let mut to_host = BufWriter::with_capacity(MAX_CHUNK_BYTES, ChunkWriter::new(connection));
    let result = match request {
        Request::WriteFiles {
            path, format, mode, ..
        } => receive(&path, format, mode, ChunkReader::new(connection))
            .map(|entries| (TransferReply::Stored { entries }, None)),
        Request::ReadFiles { path, .. } => {
            Download::open(&path).map(|download| (download.reply(), Some(download)))
        }
        _ => fail(Code::Failed, "not a file transfer request"),
    };
    let (reply, download) = result.unwrap_or_else(|error| {
        let TransferError { code, message } = error;
        (TransferReply::Failed { code, message }, None)
    });
    to_host.write_all(encode_line(&reply).as_bytes())?;
    if let Some(download) = download {
        download
            .send(&mut to_host)
            .map_err(|error| io::Error::new(io::ErrorKind::Other, error.message))?;
    }
    to_host.into_inner().map_err(|e| e.into_error())?.finish()?;
    // Closing first, perhaps with bytes from the host unread, could reset the
    // connection before the host has read the reply.
    let mut from_host = connection;
    io::copy(&mut from_host, &mut io::sink()).map(|_| ())
}

fn absolute(path: &str) -> Result<&Path> {
    if !path.starts_with('/') || path.contains('\0') {
        return fail(Code::InvalidPath, "path must be absolute");
    }
    Ok(Path::new(path))
}

// MARK: - Host to guest

/// Store what `body` holds at `path`. Returns how many entries that made.
fn receive(path: &str, format: Format, mode: Option<u32>, mut body: impl Read) -> Result<u64> {
    let path = absolute(path)?;
    match format {
        Format::File => {
            FileUpload::prepare(path, mode)?.finish(&mut body)?;
            Ok(1)
        }
        Format::Tar => {
            let is_new = prepare_directory(path)?;
            unpack(path, is_new, &mut body)
        }
    }
}

fn lost(error: io::Error) -> TransferError {
    TransferError {
        code: Code::Failed,
        message: format!("transfer interrupted: {error}"),
    }
}

/// One file being uploaded. The body goes to a temporary file beside the
/// target and replaces it only when complete, so nobody in the guest ever reads
/// half of it.
struct FileUpload {
    file: File,
    temporary: PathBuf,
    target: PathBuf,
    mode: u32,
    existing: Option<Metadata>,
}

impl FileUpload {
    fn prepare(path: &Path, mode: Option<u32>) -> Result<Self> {
        let (target, existing) = match fs::metadata(path) {
            Ok(found) if found.is_dir() => {
                return fail(
                    Code::Conflict,
                    format!("{}: is a directory", path.display()),
                )
            }
            Ok(found) if !found.is_file() => {
                return fail(
                    Code::Conflict,
                    format!("{}: not a regular file", path.display()),
                )
            }
            // Through any symbolic link, so that the link survives.
            Ok(found) => (path.canonicalize().map_err(at(path))?, Some(found)),
            Err(e) if e.kind() == io::ErrorKind::NotFound => (path.to_path_buf(), None),
            Err(e) => return Err(at(path)(e)),
        };
        let (Some(parent), Some(_)) = (target.parent(), target.file_name()) else {
            return fail(
                Code::InvalidPath,
                format!("{}: does not name a file", path.display()),
            );
        };
        create_directories(parent)?;
        let unique = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let temporary = parent.join(format!(".strato-upload-{}-{unique}", std::process::id()));
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temporary)
            .map_err(at(parent))?;
        let mode = mode
            .or(existing.as_ref().map(Metadata::mode))
            .unwrap_or(NEW_FILE_MODE)
            & 0o777;
        Ok(Self {
            file,
            temporary,
            target,
            mode,
            existing,
        })
    }

    fn finish(mut self, body: &mut impl Read) -> Result<()> {
        io::copy(body, &mut self.file).map_err(at(&self.target))?;
        if let Some(existing) = &self.existing {
            // Best effort: only root can keep another user's file theirs.
            let _ =
                std::os::unix::fs::fchown(&self.file, Some(existing.uid()), Some(existing.gid()));
        }
        self.file
            .set_permissions(Permissions::from_mode(self.mode))
            .map_err(at(&self.target))?;
        fs::rename(&self.temporary, &self.target).map_err(at(&self.target))
    }
}

impl Drop for FileUpload {
    fn drop(&mut self) {
        // Already gone after a successful rename.
        let _ = fs::remove_file(&self.temporary);
    }
}

/// Returns whether the directory had to be made.
fn prepare_directory(path: &Path) -> Result<bool> {
    match fs::metadata(path) {
        Ok(found) if found.is_dir() => Ok(false),
        Ok(_) => fail(
            Code::Conflict,
            format!("{}: not a directory", path.display()),
        ),
        Err(e) if e.kind() == io::ErrorKind::NotFound => create_directories(path),
        Err(e) => Err(at(path)(e)),
    }
}

/// `mkdir -p`, without the init's umask deciding the mode. Returns whether
/// `path` itself was made here: one that the workload made in the meantime is
/// the workload's, and so is its mode.
fn create_directories(path: &Path) -> Result<bool> {
    let mut made = false;
    let missing: Vec<&Path> = path.ancestors().take_while(|p| !p.is_dir()).collect();
    for directory in missing.into_iter().rev() {
        made = match fs::create_dir(directory) {
            Ok(()) => {
                fs::set_permissions(directory, Permissions::from_mode(NEW_DIRECTORY_MODE))
                    .map_err(at(directory))?;
                true
            }
            // Someone in the guest made it first.
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists && directory.is_dir() => false,
            Err(e) => return Err(at(directory)(e)),
        };
    }
    Ok(made)
}

/// Unpack an archive into `root`, which exists. Returns the number of entries.
///
/// Entries replace files of the same name. Directories already there keep
/// their mode: unpacking a tree into `/tmp` must not change `/tmp`. If `root`
/// `is_new`, it gets the mode of the archive's entry for it, if there is one.
/// Pipes and devices are left out, as they are from downloads.
fn unpack(root: &Path, is_new: bool, body: &mut impl Read) -> Result<u64> {
    let mut first = [0];
    if body.read(&mut first).map_err(lost)? == 0 {
        return fail(Code::InvalidArchive, "the archive is empty");
    }
    let mut body = first.chain(body);
    let mut count = 0;
    let mut new_directories = Vec::new();
    let mut root_needs_mode = is_new;
    {
        let mut archive = tar::Archive::new(&mut body);
        let entries = archive.entries().map_err(unreadable)?;
        for entry in entries {
            let mut entry = entry.map_err(unreadable)?;
            let kind = entry.header().entry_type();
            // `git archive` starts with one of these; it describes no file.
            if kind.is_pax_global_extensions() {
                continue;
            }
            if kind.is_fifo() || kind.is_character_special() || kind.is_block_special() {
                continue;
            }
            let name = entry.path().map_err(unreadable)?.into_owned();
            if name
                .components()
                .any(|part| !matches!(part, Component::Normal(_) | Component::CurDir))
            {
                return fail(
                    Code::InvalidArchive,
                    format!(
                        "archive entry {} is not inside the directory",
                        name.display()
                    ),
                );
            }
            let target = root.join(&name);
            if kind.is_dir() {
                let mode = entry.header().mode().unwrap_or(NEW_DIRECTORY_MODE) & 0o777;
                let modified = entry.header().mtime().ok();
                if target == root && root_needs_mode {
                    root_needs_mode = false;
                    // Private while its contents arrive, and the last to change.
                    fs::set_permissions(root, Permissions::from_mode(0o700)).map_err(at(root))?;
                    new_directories.insert(0, (target, mode, modified));
                    continue;
                }
                if target.is_dir() {
                    stay_inside(root, &target)?;
                    count += u64::from(target != root);
                    continue;
                }
                let nearest = target.ancestors().find(|p| p.exists()).unwrap_or(root);
                stay_inside(root, nearest)?;
                if create_directories(&target)? {
                    // Usable while its contents arrive, whatever its final mode.
                    fs::set_permissions(&target, Permissions::from_mode(0o700))
                        .map_err(at(&target))?;
                    new_directories.push((target, mode, modified));
                }
                count += 1;
                continue;
            }
            if kind.is_hard_link() {
                // Linking does not replace, unlike every other kind.
                match fs::symlink_metadata(&target) {
                    Ok(found) if !found.is_dir() => {
                        let parent = target.parent().unwrap_or(root);
                        stay_inside(root, parent)?;
                        fs::remove_file(&target).map_err(at(&target))?;
                    }
                    _ => {}
                }
            } else if !(kind.is_file()
                || kind.is_contiguous()
                || kind.is_gnu_sparse()
                || kind.is_symlink())
            {
                return fail(
                    Code::InvalidArchive,
                    format!("archive entry {} is of an unknown kind", name.display()),
                );
            }
            entry.unpack_in(root).map_err(|e| TransferError {
                code: match code_for(&e) {
                    // Escaping entries, and links to files that are not there.
                    Code::Failed | Code::NotFound => Code::InvalidArchive,
                    code => code,
                },
                message: describe(&e),
            })?;
            count += 1;
        }
    }
    // Archives are padded past their end marker. Reading on is also what tells
    // a complete body from one that was cut off.
    io::copy(&mut body, &mut io::sink()).map_err(lost)?;
    // Innermost first, so that a read-only parent does not get in the way.
    for (directory, mode, modified) in new_directories.into_iter().rev() {
        let handle = File::open(&directory).map_err(at(&directory))?;
        if let Some(modified) = modified {
            let time = filetime::FileTime::from_unix_time(modified as i64, 0);
            let _ = filetime::set_file_handle_times(&handle, None, Some(time));
        }
        handle
            .set_permissions(Permissions::from_mode(mode))
            .map_err(at(&directory))?;
    }
    Ok(count)
}

fn stay_inside(root: &Path, directory: &Path) -> Result<()> {
    let root = root.canonicalize().map_err(at(root))?;
    let directory = directory.canonicalize().map_err(at(directory))?;
    if directory.starts_with(root) {
        return Ok(());
    }
    fail(
        Code::InvalidArchive,
        format!(
            "archive entry leaves the directory through {}",
            directory.display()
        ),
    )
}

fn unreadable(error: io::Error) -> TransferError {
    TransferError {
        code: Code::InvalidArchive,
        message: format!("not a readable, uncompressed tar archive: {error}"),
    }
}

/// The tar crate's errors name the file and keep the cause underneath.
fn describe(error: &io::Error) -> String {
    let mut message = error.to_string();
    let mut source = std::error::Error::source(error);
    while let Some(cause) = source {
        message = format!("{message}: {cause}");
        source = cause.source();
    }
    message
}

// MARK: - Guest to host

/// A file or directory that is about to be sent.
struct Download {
    path: PathBuf,
    file: File,
    metadata: Metadata,
    /// Bytes in the file, or in all files of the directory together.
    size: u64,
}

impl Download {
    /// Find out everything that could stop the transfer before it starts,
    /// while the host can still be told.
    fn open(path: &str) -> Result<Self> {
        let path = absolute(path)?.to_path_buf();
        let file = open_without_waiting(&path).map_err(at(&path))?;
        let metadata = file.metadata().map_err(at(&path))?;
        let mut size = metadata.len();
        if metadata.is_dir() {
            size = 0;
            walk(&path, metadata.dev(), |entry| {
                size += entry.file.map_or(0, |_| entry.metadata.len());
                Ok(())
            })?;
        } else if !metadata.is_file() {
            return fail(
                Code::Conflict,
                format!("{}: not a file or directory", path.display()),
            );
        }
        Ok(Self {
            path,
            file,
            metadata,
            size,
        })
    }

    fn reply(&self) -> TransferReply {
        let is_directory = self.metadata.is_dir();
        TransferReply::Content {
            format: if is_directory {
                Format::Tar
            } else {
                Format::File
            },
            // Files under /proc report no size but have contents.
            size: Some(self.size).filter(|&size| is_directory || size > 0),
            mode: self.metadata.mode() & 0o777,
        }
    }

    fn send(self, output: &mut impl Write) -> Result<()> {
        if self.metadata.is_dir() {
            return pack(&self.path, self.metadata.dev(), output);
        }
        let sent = match self.size {
            0 => io::copy(&mut &self.file, output),
            size => io::copy(&mut Exactly::new(&self.file, size), output),
        };
        sent.map(|_| ()).map_err(at(&self.path))
    }
}

/// Open for reading. A named pipe answers instead of hanging.
fn open_without_waiting(path: &Path) -> io::Result<File> {
    OpenOptions::new()
        .read(true)
        .custom_flags(libc_nonblock())
        .open(path)
}

/// Something under a directory that is being sent.
struct Entry<'a> {
    /// Relative to that directory.
    name: &'a Path,
    path: &'a Path,
    metadata: &'a Metadata,
    /// Open, if it is a regular file that has not been visited yet.
    file: Option<File>,
    /// The name under which this same file has been visited.
    link_to: Option<&'a Path>,
}

/// Visit everything under `root`, but not what the kernel shows in places such
/// as `/proc`. Sockets, pipes and devices are left out, as is whatever
/// disappears meanwhile: to refuse that would make a busy directory impossible
/// to copy.
fn walk(root: &Path, device: u64, mut visit: impl FnMut(Entry<'_>) -> Result<()>) -> Result<()> {
    let mut pending = vec![(PathBuf::new(), device)];
    let mut linked = LinkedFiles::default();
    while let Some((relative, device)) = pending.pop() {
        let directory = root.join(&relative);
        let children = match fs::read_dir(&directory) {
            Err(e) if vanished(&e) && !relative.as_os_str().is_empty() => continue,
            other => other.map_err(at(&directory))?,
        };
        for child in children {
            let name = relative.join(child.map_err(at(&directory))?.file_name());
            let path = root.join(&name);
            let mut metadata = match fs::symlink_metadata(&path) {
                Err(e) if vanished(&e) => continue,
                other => other.map_err(at(&path))?,
            };
            let mut file = None;
            let link_to = linked.find(&metadata);
            if metadata.is_file() && link_to.is_none() {
                let opened = match open_without_waiting(&path) {
                    Err(e) if vanished(&e) => continue,
                    other => other.map_err(at(&path))?,
                };
                // Another file may have taken the name since.
                metadata = opened.metadata().map_err(at(&path))?;
                if !metadata.is_file() {
                    continue;
                }
                linked.remember(&metadata, &name);
                file = Some(opened);
            } else if metadata.is_dir() {
                if metadata.dev() == device || holds_files(&path) {
                    pending.push((name.clone(), metadata.dev()));
                }
            } else if !metadata.is_symlink() && link_to.is_none() {
                continue;
            }
            visit(Entry {
                name: &name,
                path: &path,
                metadata: &metadata,
                file,
                link_to: link_to.as_deref(),
            })?;
        }
    }
    Ok(())
}

/// The names of files that have several, up to a limit. A file that is not
/// remembered is sent again in full under its other names.
#[derive(Default)]
struct LinkedFiles {
    names: HashMap<(u64, u64), PathBuf>,
    bytes: usize,
}

impl LinkedFiles {
    const MAX_BYTES: usize = if cfg!(test) { 4096 } else { 4 << 20 };
    /// Roughly what an entry takes besides its name.
    const ENTRY_BYTES: usize = 64;

    fn find(&self, metadata: &Metadata) -> Option<PathBuf> {
        if !metadata.is_file() || metadata.nlink() < 2 {
            return None;
        }
        self.names.get(&(metadata.dev(), metadata.ino())).cloned()
    }

    fn remember(&mut self, metadata: &Metadata, name: &Path) {
        let bytes = name.as_os_str().len() + Self::ENTRY_BYTES;
        if metadata.nlink() > 1 && self.bytes + bytes <= Self::MAX_BYTES {
            self.bytes += bytes;
            self.names
                .insert((metadata.dev(), metadata.ino()), name.to_path_buf());
        }
    }
}

/// Write an archive of everything under `root`, under names relative to it.
fn pack(root: &Path, device: u64, output: &mut impl Write) -> Result<()> {
    let mut archive = tar::Builder::new(output);
    walk(root, device, |entry| {
        let mut header = tar::Header::new_gnu();
        header.set_metadata(entry.metadata);
        let added = if let Some(first) = entry.link_to {
            header.set_entry_type(tar::EntryType::Link);
            header.set_size(0);
            archive.append_link(&mut header, entry.name, first)
        } else if let Some(file) = entry.file {
            // The header promises this many bytes, however many the file has
            // by the time they are read.
            let contents = Exactly::new(file, entry.metadata.len());
            archive.append_data(&mut header, entry.name, contents)
        } else if entry.metadata.is_symlink() {
            match fs::read_link(entry.path) {
                Err(e) if vanished(&e) => return Ok(()),
                other => other.and_then(|to| archive.append_link(&mut header, entry.name, to)),
            }
        } else {
            archive.append_data(&mut header, entry.name, io::empty())
        };
        added.map_err(at(entry.path))
    })?;
    archive.finish().map_err(lost)
}

fn vanished(error: &io::Error) -> bool {
    error.kind() == io::ErrorKind::NotFound
}

/// Whether what is mounted here holds files, and not a view of the kernel.
fn holds_files(mount: &Path) -> bool {
    #[cfg(target_os = "linux")]
    {
        use nix::sys::statfs;
        statfs::statfs(mount).is_ok_and(|found| {
            ![
                statfs::PROC_SUPER_MAGIC,
                statfs::SYSFS_MAGIC,
                statfs::CGROUP_SUPER_MAGIC,
                statfs::CGROUP2_SUPER_MAGIC,
                statfs::DEVPTS_SUPER_MAGIC,
            ]
            .contains(&found.filesystem_type())
        })
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = mount;
        true
    }
}

/// `O_NONBLOCK`; the crate only links libc's bindings on Linux.
fn libc_nonblock() -> i32 {
    #[cfg(target_os = "linux")]
    return libc::O_NONBLOCK;
    #[cfg(not(target_os = "linux"))]
    return 0x4;
}

/// Reads exactly this many bytes, and calls it an error if there are fewer.
struct Exactly<R> {
    inner: R,
    left: u64,
}

impl<R: Read> Exactly<R> {
    fn new(inner: R, size: u64) -> Self {
        Self { inner, left: size }
    }
}

impl<R: Read> Read for Exactly<R> {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        let wanted = buffer
            .len()
            .min(usize::try_from(self.left).unwrap_or(usize::MAX));
        if wanted == 0 {
            return Ok(0);
        }
        let count = self.inner.read(&mut buffer[..wanted])?;
        if count == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "the file got shorter while it was being read",
            ));
        }
        self.left -= count as u64;
        Ok(count)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader};
    use std::os::unix::fs::symlink;
    use std::os::unix::net::UnixStream;
    use std::sync::atomic::{AtomicU32, Ordering};

    /// A directory that is removed afterwards.
    struct Scratch(PathBuf);

    impl Scratch {
        fn new() -> Self {
            static NEXT: AtomicU32 = AtomicU32::new(0);
            let path = std::env::temp_dir().join(format!(
                "strato-files-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir(&path).unwrap();
            Scratch(path)
        }
        fn at(&self, name: &str) -> PathBuf {
            self.0.join(name)
        }
        fn text(&self, name: &str) -> String {
            fs::read_to_string(self.at(name)).unwrap()
        }
        fn names(&self) -> Vec<String> {
            let mut names: Vec<String> = fs::read_dir(&self.0)
                .unwrap()
                .map(|e| e.unwrap().file_name().into_string().unwrap())
                .collect();
            names.sort();
            names
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    /// Serve `request` while the host sends `body`, and return the guest's reply
    /// and what follows it, or an error if that was cut off.
    fn exchange(request: Request, body: &[u8]) -> (TransferReply, io::Result<Vec<u8>>) {
        let (host, guest) = UnixStream::pair().unwrap();
        std::thread::scope(|scope| {
            scope.spawn(move || {
                let _ = serve(&guest, request);
            });
            let sender = scope.spawn(|| {
                let mut writer = ChunkWriter::new(&host);
                writer
                    .write_all(body)
                    .and_then(|_| writer.finish())
                    .unwrap();
            });
            let mut reader = BufReader::new(ChunkReader::new(&host));
            let mut line = String::new();
            reader.read_line(&mut line).unwrap();
            let mut rest = vec![];
            let ended = reader.read_to_end(&mut rest).map(|_| rest);
            sender.join().unwrap();
            // Lets the guest go.
            host.shutdown(std::net::Shutdown::Write).unwrap();
            (serde_json::from_str(&line).unwrap(), ended)
        })
    }

    fn upload(path: &Path, format: Format, mode: Option<u32>, body: &[u8]) -> TransferReply {
        let request = Request::WriteFiles {
            path: path.to_str().unwrap().into(),
            format,
            mode,
            session_id: None,
        };
        let (reply, rest) = exchange(request, body);
        assert_eq!(rest.unwrap(), b"");
        reply
    }

    fn download(path: &Path) -> (TransferReply, io::Result<Vec<u8>>) {
        let request = Request::ReadFiles {
            path: path.to_str().unwrap().into(),
            session_id: None,
        };
        exchange(request, b"")
    }

    #[track_caller]
    fn expect_error(reply: &TransferReply, expected: Code) -> String {
        match reply {
            TransferReply::Failed { code, message } if *code == expected => message.clone(),
            other => panic!("expected {expected:?}, got {other:?}"),
        }
    }

    #[track_caller]
    fn expect_stored(reply: &TransferReply, entries: u64) {
        assert_eq!(*reply, TransferReply::Stored { entries });
    }

    fn header(kind: tar::EntryType, size: u64, mode: u32) -> tar::Header {
        let mut header = tar::Header::new_gnu();
        header.set_entry_type(kind);
        header.set_size(size);
        header.set_mode(mode);
        header.set_mtime(1_700_000_000);
        header
    }

    /// An archive entry under a name the tar crate would refuse to write.
    fn append_raw(archive: &mut tar::Builder<Vec<u8>>, name: &str, link: Option<&str>) {
        let kind = link.map_or(tar::EntryType::Regular, |_| tar::EntryType::Symlink);
        let mut header = header(kind, 0, 0o644);
        header.as_gnu_mut().unwrap().name[..name.len()].copy_from_slice(name.as_bytes());
        if let Some(link) = link {
            header.as_gnu_mut().unwrap().linkname[..link.len()].copy_from_slice(link.as_bytes());
        }
        header.set_cksum();
        archive.append(&header, io::empty()).unwrap();
    }

    #[test]
    fn a_new_file_gets_its_parents_and_the_default_mode() {
        let dir = Scratch::new();
        // More than one chunk, and not a multiple of one.
        let body: Vec<u8> = (0..200_001u32).map(|n| n as u8).collect();
        expect_stored(&upload(&dir.at("a/b/data"), Format::File, None, &body), 1);
        assert_eq!(fs::read(dir.at("a/b/data")).unwrap(), body);
        let mode = |name| fs::metadata(dir.at(name)).unwrap().mode() & 0o777;
        assert_eq!((mode("a/b/data"), mode("a/b")), (0o644, 0o755));
    }

    #[test]
    fn replacing_a_file_keeps_its_mode_and_the_link_to_it() {
        let dir = Scratch::new();
        fs::write(dir.at("real"), "old").unwrap();
        fs::set_permissions(dir.at("real"), Permissions::from_mode(0o750)).unwrap();
        symlink("real", dir.at("link")).unwrap();
        expect_stored(&upload(&dir.at("link"), Format::File, None, b"new"), 1);
        assert_eq!(dir.text("real"), "new");
        assert_eq!(fs::metadata(dir.at("real")).unwrap().mode() & 0o777, 0o750);
        assert_eq!(dir.names(), ["link", "real"]);

        expect_stored(&upload(&dir.at("real"), Format::File, Some(0o4711), b""), 1);
        assert_eq!(fs::metadata(dir.at("real")).unwrap().mode() & 0o7777, 0o711);
    }

    #[test]
    fn an_interrupted_upload_leaves_the_old_file() {
        let dir = Scratch::new();
        fs::write(dir.at("data"), "old").unwrap();
        let (mut host, guest) = UnixStream::pair().unwrap();
        host.write_all(&5u32.to_be_bytes()).unwrap();
        host.write_all(b"new").unwrap();
        host.shutdown(std::net::Shutdown::Write).unwrap();
        let request = Request::WriteFiles {
            path: dir.at("data").to_str().unwrap().to_string(),
            format: Format::File,
            mode: None,
            session_id: None,
        };
        serve(&guest, request).unwrap();
        assert_eq!(dir.text("data"), "old");
        assert_eq!(dir.names(), ["data"]);
    }

    #[test]
    fn mistakes_are_explained() {
        let dir = Scratch::new();
        fs::write(dir.at("file"), "").unwrap();
        for (path, format, code) in [
            (PathBuf::from("relative"), Format::File, Code::InvalidPath),
            (dir.0.clone(), Format::File, Code::Conflict),
            (dir.at("file"), Format::Tar, Code::Conflict),
            (dir.at("file/below"), Format::File, Code::Conflict),
            (PathBuf::from("/dev/null"), Format::File, Code::Conflict),
        ] {
            // More than the connection buffers, so the guest has to keep reading.
            expect_error(&upload(&path, format, None, &[7; 1 << 20]), code);
        }
        let (response, ..) = download(&dir.at("missing"));
        expect_error(&response, Code::NotFound);
        let (response, ..) = download(Path::new("/dev/null"));
        expect_error(&response, Code::Conflict);
    }

    #[test]
    fn a_tree_survives_the_round_trip() {
        let (from, to) = (Scratch::new(), Scratch::new());
        let long = "n".repeat(150);
        fs::create_dir_all(from.at("src/deep")).unwrap();
        fs::create_dir(from.at("empty")).unwrap();
        fs::write(from.at("src/deep/run.sh"), "#!/bin/sh\n").unwrap();
        fs::write(from.at(&format!("src/{long}")), "long").unwrap();
        fs::set_permissions(from.at("src/deep/run.sh"), Permissions::from_mode(0o755)).unwrap();
        symlink("deep/run.sh", from.at("src/link")).unwrap();
        symlink("/nowhere", from.at("dangling")).unwrap();
        let _socket = std::os::unix::net::UnixListener::bind(from.at("socket")).unwrap();
        fs::set_permissions(from.at("src/deep"), Permissions::from_mode(0o555)).unwrap();
        let old = filetime::FileTime::from_unix_time(1_600_000_000, 0);
        filetime::set_file_mtime(from.at("src/deep/run.sh"), old).unwrap();
        filetime::set_file_mtime(from.at("src/deep"), old).unwrap();

        let (reply, body) = download(&from.0);
        let body = body.unwrap();
        assert!(matches!(
            reply,
            TransferReply::Content {
                format: Format::Tar,
                size: Some(14),
                ..
            }
        ));
        expect_stored(&upload(&to.at("tree"), Format::Tar, None, &body), 7);

        assert_eq!(to.text("tree/src/link"), "#!/bin/sh\n");
        assert_eq!(to.text(&format!("tree/src/{long}")), "long");
        assert_eq!(
            fs::read_link(to.at("tree/dangling")).unwrap(),
            Path::new("/nowhere")
        );
        assert!(to.at("tree/empty").is_dir());
        let deep = fs::metadata(to.at("tree/src/deep")).unwrap();
        assert_eq!((deep.mode() & 0o777, deep.mtime()), (0o555, 1_600_000_000));
        let script = fs::metadata(to.at("tree/src/deep/run.sh")).unwrap();
        assert_eq!(
            (script.mode() & 0o777, script.mtime()),
            (0o755, 1_600_000_000)
        );
        // Writable again, for a test user who is not root.
        for dir in [&from.at("src/deep"), &to.at("tree/src/deep")] {
            fs::set_permissions(dir, Permissions::from_mode(0o755)).unwrap();
        }
        // Again over the result, as a second upload of a changed tree would be.
        expect_stored(&upload(&to.at("tree"), Format::Tar, None, &body), 7);
    }

    #[test]
    fn hard_links_stay_links_and_are_sent_once() {
        let (from, to) = (Scratch::new(), Scratch::new());
        let long = "n".repeat(150);
        fs::create_dir(from.at("sub")).unwrap();
        fs::write(from.at("a"), [7; 5000]).unwrap();
        fs::hard_link(from.at("a"), from.at(&format!("sub/{long}"))).unwrap();
        fs::hard_link(from.at("a"), from.at("sub/b")).unwrap();
        let (reply, body) = download(&from.0);
        assert!(matches!(
            reply,
            TransferReply::Content {
                size: Some(5000),
                ..
            }
        ));
        expect_stored(&upload(&to.0, Format::Tar, None, &body.unwrap()), 4);
        let first = fs::metadata(to.at("a")).unwrap();
        assert_eq!((first.len(), first.nlink()), (5000, 3));
    }

    #[test]
    fn too_many_hard_links_are_sent_as_copies() {
        let (from, to) = (Scratch::new(), Scratch::new());
        for number in 0..200 {
            let name = from.at(&format!("{number}"));
            fs::write(&name, format!("{number}")).unwrap();
            fs::hard_link(&name, from.at(&format!("{number}-link"))).unwrap();
        }
        let (_, body) = download(&from.0);
        expect_stored(&upload(&to.0, Format::Tar, None, &body.unwrap()), 400);
        let mut linked = 0;
        for number in 0..200 {
            for name in [format!("{number}"), format!("{number}-link")] {
                assert_eq!(to.text(&name), number.to_string());
            }
            linked += usize::from(fs::metadata(to.at(&format!("{number}"))).unwrap().nlink() == 2);
        }
        assert!((1..200).contains(&linked), "{linked} files are linked");
    }

    #[test]
    fn a_replaced_file_does_not_stand_in_for_the_old_one() {
        let dir = Scratch::new();
        fs::write(dir.at("a"), "old").unwrap();
        fs::hard_link(dir.at("a"), dir.at("b")).unwrap();
        let before = fs::metadata(dir.at("a")).unwrap();
        fs::write(dir.at("new"), "new").unwrap();
        fs::rename(dir.at("new"), dir.at("a")).unwrap();
        // What the walk remembers is what it opened, not what it had listed.
        let mut linked = LinkedFiles::default();
        let opened = open_without_waiting(&dir.at("a")).unwrap();
        linked.remember(&opened.metadata().unwrap(), Path::new("a"));
        assert_eq!(linked.find(&before), None);
        assert_eq!(linked.find(&fs::metadata(dir.at("b")).unwrap()), None);
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn only_mounts_that_hold_files_are_entered() {
        assert!(holds_files(&std::env::temp_dir()));
        assert!(!holds_files(Path::new("/proc")));
        assert!(!holds_files(Path::new("/missing")));
    }

    #[test]
    fn unpacking_leaves_the_directory_itself_alone() {
        let dir = Scratch::new();
        fs::set_permissions(&dir.0, Permissions::from_mode(0o770)).unwrap();
        let mut archive = tar::Builder::new(vec![]);
        // What `git archive` and `tar -C tree .` begin with.
        let comment = b"30 comment=0123456789abcdef0123\n";
        let mut global = header(tar::EntryType::XGlobalHeader, comment.len() as u64, 0o644);
        archive
            .append_data(&mut global, "pax_global_header", &comment[..])
            .unwrap();
        let mut root = header(tar::EntryType::Directory, 0, 0o700);
        archive.append_data(&mut root, "./", io::empty()).unwrap();
        let mut file = header(tar::EntryType::Regular, 2, 0o600);
        archive.append_data(&mut file, "./f", &b"ok"[..]).unwrap();
        let body = archive.into_inner().unwrap();
        expect_stored(&upload(&dir.0, Format::Tar, None, &body), 1);
        assert_eq!(fs::metadata(&dir.0).unwrap().mode() & 0o777, 0o770);
        assert_eq!(dir.names(), ["f"]);
    }

    #[test]
    fn only_a_directory_made_here_counts_as_new() {
        let scratch = Scratch::new();
        let path = scratch.at("a/b");
        assert!(create_directories(&path).unwrap());
        // Its parent is missing no longer, and neither is it.
        assert!(!create_directories(&path).unwrap());
        assert!(!prepare_directory(&path).unwrap());
    }

    #[test]
    fn a_directory_does_not_replace_a_file() {
        let dir = Scratch::new();
        fs::write(dir.at("f"), "kept").unwrap();
        for name in ["f", "f/below"] {
            let mut archive = tar::Builder::new(vec![]);
            let mut sub = header(tar::EntryType::Directory, 0, 0o755);
            archive.append_data(&mut sub, name, io::empty()).unwrap();
            let body = archive.into_inner().unwrap();
            let response = upload(&dir.0, Format::Tar, None, &body);
            expect_error(&response, Code::Conflict);
        }
        assert_eq!(dir.text("f"), "kept");
    }

    #[test]
    fn a_new_directory_gets_the_mode_it_had() {
        let dir = Scratch::new();
        // Not writable, which must not get in the way of its contents.
        for mode in [0o700, 0o555] {
            let mut archive = tar::Builder::new(vec![]);
            let mut root = header(tar::EntryType::Directory, 0, mode);
            archive.append_data(&mut root, "./", io::empty()).unwrap();
            let mut sub = header(tar::EntryType::Directory, 0, 0o750);
            archive.append_data(&mut sub, "./sub", io::empty()).unwrap();
            let mut file = header(tar::EntryType::Regular, 2, 0o644);
            archive
                .append_data(&mut file, "./sub/f", &b"ok"[..])
                .unwrap();
            let body = archive.into_inner().unwrap();
            let new = dir.at(&format!("parent/{mode:o}"));
            expect_stored(&upload(&new, Format::Tar, None, &body), 2);
            assert_eq!(fs::read_to_string(new.join("sub/f")).unwrap(), "ok");
            for (path, mode) in [
                (new.clone(), mode),
                (new.join("sub"), 0o750),
                (dir.at("parent"), NEW_DIRECTORY_MODE),
            ] {
                assert_eq!(fs::metadata(path).unwrap().mode() & 0o777, mode);
            }
            fs::set_permissions(&new, Permissions::from_mode(0o700)).unwrap();
        }
    }

    #[test]
    fn pipes_and_devices_are_left_out() {
        let dir = Scratch::new();
        let mut archive = tar::Builder::new(vec![]);
        for (name, kind) in [
            ("pipe", tar::EntryType::Fifo),
            ("tty", tar::EntryType::Char),
            ("disk", tar::EntryType::Block),
        ] {
            let mut special = header(kind, 0, 0o644);
            archive
                .append_data(&mut special, name, io::empty())
                .unwrap();
        }
        let mut file = header(tar::EntryType::Regular, 2, 0o644);
        archive.append_data(&mut file, "f", &b"ok"[..]).unwrap();
        let body = archive.into_inner().unwrap();
        expect_stored(&upload(&dir.0, Format::Tar, None, &body), 1);
        assert_eq!(dir.names(), ["f"]);
    }

    #[test]
    fn hard_links_can_be_unpacked_twice() {
        let dir = Scratch::new();
        let mut archive = tar::Builder::new(vec![]);
        let mut file = header(tar::EntryType::Regular, 2, 0o600);
        archive.append_data(&mut file, "one", &b"ok"[..]).unwrap();
        let mut link = header(tar::EntryType::Link, 0, 0o600);
        archive.append_link(&mut link, "two", "one").unwrap();
        let body = archive.into_inner().unwrap();
        for _ in 0..2 {
            expect_stored(&upload(&dir.0, Format::Tar, None, &body), 2);
            assert_eq!(fs::metadata(dir.at("two")).unwrap().nlink(), 2);
        }
    }

    #[test]
    fn archives_cannot_write_outside_their_directory() {
        let dir = Scratch::new();
        fs::create_dir(dir.at("outside")).unwrap();
        let outside = dir.at("outside");
        for case in ["../escaped", "/escaped", "a/../../escaped"] {
            let mut archive = tar::Builder::new(vec![]);
            append_raw(&mut archive, case, None);
            let body = archive.into_inner().unwrap();
            let response = upload(&dir.at("in"), Format::Tar, None, &body);
            expect_error(&response, Code::InvalidArchive);
        }
        // Through a link the same archive made, by a file, a hard link and a directory.
        for kind in [
            tar::EntryType::Regular,
            tar::EntryType::Link,
            tar::EntryType::Directory,
        ] {
            fs::write(outside.join("victim"), "safe").unwrap();
            let mut archive = tar::Builder::new(vec![]);
            append_raw(&mut archive, "door", Some(outside.to_str().unwrap()));
            let mut file = header(tar::EntryType::Regular, 0, 0o644);
            archive.append_data(&mut file, "own", io::empty()).unwrap();
            let mut through = header(kind, 0, 0o644);
            if kind == tar::EntryType::Link {
                archive.append_link(&mut through, "door/victim", "own")
            } else if kind == tar::EntryType::Directory {
                archive.append_data(&mut through, "door/new/deep", io::empty())
            } else {
                archive.append_data(&mut through, "door/victim", io::empty())
            }
            .unwrap();
            let body = archive.into_inner().unwrap();
            let response = upload(&dir.at("in"), Format::Tar, None, &body);
            expect_error(&response, Code::InvalidArchive);
            assert_eq!(fs::read_to_string(outside.join("victim")).unwrap(), "safe");
            assert_eq!(fs::read_dir(&outside).unwrap().count(), 1);
        }
        assert_eq!(dir.names(), ["in", "outside"]);
    }

    #[test]
    fn damaged_archives_are_refused() {
        let dir = Scratch::new();
        let mut archive = tar::Builder::new(vec![]);
        let mut unknown = header(tar::EntryType::new(b'Z'), 0, 0o644);
        archive.append_data(&mut unknown, "u", io::empty()).unwrap();
        let unknown = archive.into_inner().unwrap();
        let mut archive = tar::Builder::new(vec![]);
        let mut file = header(tar::EntryType::Regular, 2000, 0o644);
        archive
            .append_data(&mut file, "f", &[7u8; 2000][..])
            .unwrap();
        let short = archive.into_inner().unwrap()[..1500].to_vec();
        for body in [
            &b""[..],
            b"\x1f\x8b not a tar",
            &[9; 4096],
            &unknown,
            &short,
        ] {
            let response = upload(&dir.0, Format::Tar, None, body);
            expect_error(&response, Code::InvalidArchive);
        }
    }

    #[test]
    fn files_that_hide_their_size_are_read_to_their_end() {
        if !cfg!(target_os = "linux") {
            return;
        }
        let (reply, body) = download(Path::new("/proc/self/status"));
        assert!(matches!(
            reply,
            TransferReply::Content {
                format: Format::File,
                size: None,
                ..
            }
        ));
        assert!(body.unwrap().starts_with(b"Name:"));
    }

    #[test]
    fn a_file_that_shrinks_is_an_error_not_a_short_file() {
        let mut reader = Exactly::new(&b"abc"[..], 5);
        let error = reader.read_to_end(&mut vec![]).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::UnexpectedEof);
        let mut taken = vec![];
        Exactly::new(&b"abcdef"[..], 5)
            .read_to_end(&mut taken)
            .unwrap();
        assert_eq!(taken, b"abcde");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn filesystem_errors_keep_their_meaning() {
        for (errno, code) in [
            (libc::ENOSPC, Code::NoSpace),
            (libc::EROFS, Code::PermissionDenied),
            (libc::EACCES, Code::PermissionDenied),
            (libc::ENOTDIR, Code::Conflict),
            (libc::EISDIR, Code::Conflict),
            (libc::EIO, Code::Failed),
        ] {
            assert_eq!(code_for(&io::Error::from_raw_os_error(errno)), code);
        }
    }
}
