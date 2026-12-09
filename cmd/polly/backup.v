module main

import os
import pollybackup
import pollymeta

fn (cli PollyDbCli) run_backup() ! {
	if cli.args.len == 3 && cli.args[1] == 'create' {
		pollybackup.create(pollymeta.open_default()!, cli.args[2], backup_passphrase()!)!
		println('Instance backup written to ${cli.args[2]}')
		return
	}
	if cli.args.len == 5 && cli.args[1] == 'restore' && cli.args[3] == '--meta-dir' {
		pollybackup.restore(cli.args[2], cli.args[4], backup_passphrase()!)!
		println('Instance restored to ${cli.args[4]}')
		return
	}
	return error('usage: polly backup create <archive> | polly backup restore <archive> --meta-dir <new-directory>')
}

fn backup_passphrase() !string {
	password := os.getenv('POLLY_BACKUP_PASSPHRASE')
	if password.len < 12 || password.len > 1024 {
		return error('set POLLY_BACKUP_PASSPHRASE to a passphrase between 12 and 1024 bytes')
	}
	return password
}
