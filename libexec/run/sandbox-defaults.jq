# Manifest and profile access replace these defaults field by field.
def sandbox_defaults:
  {read:[], write:[], execute:[], domains:[], pty:false,
   local_bind:false, local_outbound:false, local_ports:[]} +
  {deny_read:[
     "**/.env", "**/.env.*", "**/.direnv/**", "**/.netrc",
     "**/.git-credentials", "**/.npmrc", "**/.pypirc",
     "**/*.key", "**/*.pem", "**/*.p12", "**/*.pfx"
   ],
   deny_write:[
     "**/.env", "**/.env.*", "**/.direnv/**", "**/.netrc",
     "**/.git-credentials", "**/.npmrc", "**/.pypirc",
     "**/*.key", "**/*.pem", "**/*.p12", "**/*.pfx",
     "**/.shellfish", "**/.shellfish/**",
     "**/.git/config", "**/.git/hooks/**"
   ]};
