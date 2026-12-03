# Security

Hukam executes configured commands with the permissions of the user running the service. Treat `config/config.json` as trusted executable configuration.

Commands are passed directly to the operating system as argument arrays. Hukam does not invoke a shell for configured commands.

Speech recognition is performed locally using Vosk. Configured commands may have their own network behavior.

Please report security concerns privately to the repository maintainers rather than publishing exploitable details.
