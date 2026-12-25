# the secrets tool stores, lists and returns a value, and refuses a wrong passphrase
export SECRETS_DIR=$PWD/v SECRETS_PASSPHRASE=smoke; s=$OUT/bin/secrets
$s set KEY 'some value'; [ "$($s get KEY)" = 'some value' ]; $s list | grep -q KEY; ! SECRETS_PASSPHRASE=other $s get KEY
