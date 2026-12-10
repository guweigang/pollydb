// A streaming encrypted tar. Every record authenticates its sequence and length.
// An authenticated empty record marks EOF, including after an empty tar.
use ring::{
    aead::{self, Aad, LessSafeKey, Nonce, UnboundKey},
    pbkdf2,
    rand::{SecureRandom, SystemRandom},
};
#[cfg(unix)]
use std::os::unix::fs::OpenOptionsExt;
use std::{
    ffi::{CStr, c_char},
    fs::{self, File, OpenOptions},
    io::{self, BufReader, BufWriter, Read, Write},
    num::NonZeroU32,
    path::{Component, Path},
};

const MAGIC: &[u8; 8] = b"POLLYB01";
const RECORD: usize = 1024 * 1024;
const TAG: usize = 16;

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn key(password: &[u8], salt: &[u8]) -> io::Result<LessSafeKey> {
    let mut derived = [0; 32];
    pbkdf2::derive(
        pbkdf2::PBKDF2_HMAC_SHA256,
        NonZeroU32::new(600_000).unwrap(),
        salt,
        password,
        &mut derived,
    );
    let result = UnboundKey::new(&aead::AES_256_GCM, &derived)
        .map(LessSafeKey::new)
        .map_err(|_| invalid("could not initialize encryption"));
    derived.fill(0);
    result
}

fn nonce(index: u64, size: u32) -> Nonce {
    let mut bytes = [0; 12];
    bytes[..8].copy_from_slice(&index.to_be_bytes());
    bytes[8..].copy_from_slice(&size.to_be_bytes());
    Nonce::assume_unique_for_key(bytes)
}

struct SealedWriter<W> {
    file: W,
    key: LessSafeKey,
    index: u64,
    buffer: Vec<u8>,
}

impl<W: Write> SealedWriter<W> {
    fn record(&mut self) -> io::Result<()> {
        let size = self.buffer.len() as u32;
        self.key
            .seal_in_place_append_tag(nonce(self.index, size), Aad::from(MAGIC), &mut self.buffer)
            .map_err(|_| invalid("could not encrypt backup"))?;
        self.file.write_all(&size.to_be_bytes())?;
        self.file.write_all(&self.buffer)?;
        self.buffer.clear();
        self.index = self
            .index
            .checked_add(1)
            .ok_or_else(|| invalid("backup is too large"))?;
        Ok(())
    }
}

impl<W: Write> Write for SealedWriter<W> {
    fn write(&mut self, input: &[u8]) -> io::Result<usize> {
        let count = (RECORD - self.buffer.len()).min(input.len());
        self.buffer.extend_from_slice(&input[..count]);
        if self.buffer.len() == RECORD {
            self.record()?;
        }
        Ok(count)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}

struct SealedReader<R> {
    file: R,
    key: LessSafeKey,
    index: u64,
    buffer: Vec<u8>,
    position: usize,
    done: bool,
}

impl<R: Read> Read for SealedReader<R> {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        if self.done || output.is_empty() {
            return Ok(0);
        }
        if self.position == self.buffer.len() {
            let mut header = [0; 4];
            self.file.read_exact(&mut header)?;
            let size = u32::from_be_bytes(header);
            if size as usize > RECORD {
                return Err(invalid("invalid encrypted backup record size"));
            }
            self.buffer.resize(size as usize + TAG, 0);
            self.file.read_exact(&mut self.buffer)?;
            self.key
                .open_in_place(nonce(self.index, size), Aad::from(MAGIC), &mut self.buffer)
                .map_err(|_| invalid("wrong backup passphrase or corrupt archive"))?;
            self.index = self
                .index
                .checked_add(1)
                .ok_or_else(|| invalid("backup is too large"))?;
            self.buffer.truncate(size as usize);
            self.position = 0;
            if size == 0 {
                if self.file.read(&mut [0])? != 0 {
                    return Err(invalid("trailing data after backup"));
                }
                self.done = true;
                return Ok(0);
            }
        }
        let count = output.len().min(self.buffer.len() - self.position);
        output[..count].copy_from_slice(&self.buffer[self.position..self.position + count]);
        self.position += count;
        Ok(count)
    }
}

fn tar_tree<W: Write>(archive: &mut tar::Builder<W>, base: &Path, path: &Path) -> io::Result<()> {
    let absolute = base.join(path);
    let metadata = fs::symlink_metadata(&absolute)?;
    if metadata.is_dir() {
        if !path.as_os_str().is_empty() {
            archive.append_dir(path, &absolute)?;
        }
        for item in fs::read_dir(absolute)? {
            tar_tree(archive, base, &path.join(item?.file_name()))?;
        }
    } else if metadata.is_file() {
        archive.append_file(path, &mut File::open(absolute)?)?;
    } else {
        return Err(invalid("backup contains a link or special file"));
    }
    Ok(())
}

fn seal(source: &Path, target: &Path, password: &[u8]) -> io::Result<()> {
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    options.mode(0o600);
    let mut file = BufWriter::new(options.open(target)?);
    let mut salt = [0; 32];
    SystemRandom::new()
        .fill(&mut salt)
        .map_err(|_| invalid("random source failed"))?;
    file.write_all(MAGIC)?;
    file.write_all(&salt)?;
    let writer = SealedWriter {
        file,
        key: key(password, &salt)?,
        index: 0,
        buffer: Vec::with_capacity(RECORD + TAG),
    };
    let mut archive = tar::Builder::new(writer);
    tar_tree(&mut archive, source, Path::new(""))?;
    let mut writer = archive.into_inner()?;
    if !writer.buffer.is_empty() {
        writer.record()?;
    }
    writer.record()?;
    writer.flush()?;
    writer.file.get_ref().sync_all()
}

fn unseal(source: &Path, target: &Path, password: &[u8]) -> io::Result<()> {
    let mut file = BufReader::new(File::open(source)?);
    let mut magic = [0; 8];
    let mut salt = [0; 32];
    file.read_exact(&mut magic)?;
    if &magic != MAGIC {
        return Err(invalid("unrecognized PollyDB backup version"));
    }
    file.read_exact(&mut salt)?;
    let reader = SealedReader {
        file,
        key: key(password, &salt)?,
        index: 0,
        buffer: Vec::new(),
        position: 0,
        done: false,
    };
    let mut archive = tar::Archive::new(reader);
    for item in archive.entries()? {
        let mut item = item?;
        let path = item.path()?.into_owned();
        if !path.components().all(|part| match part {
            Component::Normal(name) => name
                .to_str()
                .is_some_and(|text| !text.contains([':', '\\'])),
            _ => false,
        }) {
            return Err(invalid("unsafe path in backup"));
        }
        let destination = target.join(path);
        let entry = item.header().entry_type();
        if entry.is_dir() {
            fs::create_dir_all(&destination)?;
        } else if entry.is_file() {
            fs::create_dir_all(
                destination
                    .parent()
                    .ok_or_else(|| invalid("file has no parent"))?,
            )?;
            let mut options = OpenOptions::new();
            options.write(true).create_new(true);
            #[cfg(unix)]
            options.mode(0o600);
            let mut output = options.open(destination)?;
            io::copy(&mut item, &mut output)?;
        } else {
            return Err(invalid("backup contains a link or special file"));
        }
    }
    let mut reader = archive.into_inner();
    let mut tail = [0; 4096];
    loop {
        let count = reader.read(&mut tail)?;
        if count == 0 {
            break;
        }
        if tail[..count].iter().any(|byte| *byte != 0) {
            return Err(invalid("trailing data in backup tar"));
        }
    }
    Ok(())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn polly_instance_archive(
    opening: bool,
    source: *const c_char,
    target: *const c_char,
    password: *const c_char,
    output: *mut std::ffi::c_void,
    emit: super::Emit,
) -> i32 {
    let result = (|| {
        let source = unsafe { CStr::from_ptr(source) }
            .to_str()
            .map_err(|_| invalid("invalid archive source path"))?;
        let target = unsafe { CStr::from_ptr(target) }
            .to_str()
            .map_err(|_| invalid("invalid archive target path"))?;
        let password = unsafe { CStr::from_ptr(password) }.to_bytes();
        if !(12..=1024).contains(&password.len()) {
            return Err(invalid(
                "backup passphrase must be between 12 and 1024 bytes",
            ));
        }
        if opening {
            unseal(Path::new(source), Path::new(target), password)
        } else {
            seal(Path::new(source), Path::new(target), password)
        }
    })();
    match result {
        Ok(()) => 0,
        Err(error) => {
            let message = error.to_string();
            // The caller copies the message before this function returns.
            emit(output, message.as_ptr().cast(), message.len() as u64);
            1
        }
    }
}
