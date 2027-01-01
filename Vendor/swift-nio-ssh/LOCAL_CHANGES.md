# Local change to swift-nio-ssh 0.3.8

Files: `Sources/NIOSSH/NIOSSHHandler.swift` and
`Sources/NIOSSH/Connection State Machine/SSHConnectionStateMachine.swift`.

An SSH server may renew the session keys at any time (common triggers are 1 GB
of data or a time limit). While keys are being exchanged no channel message may
be sent. Upstream rejects such messages, so an SFTP read, a window update or a
channel close issued in that moment is lost and its caller waits forever.

The handler now holds these messages in order and sends them as soon as the
exchange allows it. They fail if the connection closes first. No algorithm,
packet format or host-key check was changed.
