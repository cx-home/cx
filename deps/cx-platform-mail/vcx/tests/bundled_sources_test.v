import os
import code
import mail as _

// cx-core-code#72 step 2 (cx-platform-mail#6): importing this repository's
// module runs its init(), which registers every stdlib source the repository
// ships under the resolver name the front door's deps.cxd row declares; `code`
// answers each from the registration, byte-identical to the file.
const registered = ['cx-platform/imap', 'cx-platform/smtp']

fn test_mail_registers_its_bundled_sources() {
	have := code.product_registered_sources()
	for name in registered {
		assert name in have, '`${name}` is not registered by this repository (cx-core-code#72)'
		file := name.all_after('/') + '.cx'
		want := os.read_file(os.join_path(@DIR, '..', '..', 'stdlib', file)) or { panic(err) }
		got := code.bundled_stdlib_source(name) or { '' }
		assert got == want, '`${name}` answers a source that is not this repository\'s stdlib/${file}'
	}
}
