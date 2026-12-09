module pollypg

fn C.polly_instance_archive(bool, &char, &char, &char, voidptr, PgwireEmit) int

pub fn instance_archive(opening bool, source string, destination string, passphrase string) ! {
	if passphrase.len < 12 || passphrase.len > 1024 || passphrase.contains('\x00') {
		return error('backup passphrase must be between 12 and 1024 bytes')
	}
	mut message := ''
	if C.polly_instance_archive(opening, source.str, destination.str, passphrase.str, &message, copy_verifier) != 0 {
		return error(message)
	}
}
