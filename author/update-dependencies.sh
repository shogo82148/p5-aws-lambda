#!/bin/bash

set -euxo pipefail

cd "$(dirname "$0")"

function update {
    MODULE=$1
    VERSION_NAME=$2
    FILE_NAME=$3

    if ! grep -q "^${VERSION_NAME}=" "$FILE_NAME"; then
        echo "$VERSION_NAME is not found in $FILE_NAME" >&2
        exit 1
    fi

    # --fail: treat HTTP errors as failures instead of passing the error body to jq.
    # --retry: metacpan sometimes returns transient errors (e.g. rate limiting).
    VERSION=$(curl -sSL --fail --retry 5 --retry-all-errors --retry-delay 5 "https://fastapi.metacpan.org/v1/release/$MODULE" | jq -r '.version // empty')

    # guard against empty or unexpected values; never write a broken version.
    if ! [[ "$VERSION" =~ ^v?[0-9][0-9._]*$ ]]; then
        echo "failed to get the version of $MODULE: '$VERSION'" >&2
        exit 1
    fi

    echo "update $MODULE $VERSION_NAME $FILE_NAME $VERSION"

    export VERSION_NAME
    export VERSION
    perl -i -pe 's/^\Q$ENV{VERSION_NAME}\E=.+$/$ENV{VERSION_NAME}=$ENV{VERSION}/' "$FILE_NAME"
}

update Net-SSLeay NET_SSLEAY_VERSION build-perl-al2023.sh
update AWS-XRay AWS_XRAY_VERSION build-perl-al2023.sh
update JSON JSON_VERSION build-perl-al2023.sh
update JSON-XS JSON_XS_VERSION build-perl-al2023.sh
update Cpanel-JSON-XS CPANEL_JSON_XS_VERSION build-perl-al2023.sh
update JSON-MaybeXS JSON_MAYBEXS_VERSION build-perl-al2023.sh
update YAML YAML_VERSION build-perl-al2023.sh
update YAML-Tiny YAML_TINY_VERSION build-perl-al2023.sh
update YAML-LibYAML YAML_XS_VERSION build-perl-al2023.sh
update IO-Socket-SSL IO_SOCKET_SSL_VERSION build-perl-al2023.sh
update Mozilla-CA MOZILLA_CA_VERSION build-perl-al2023.sh
update local-lib LOCAL_LIB_VERSION build-perl-al2023.sh

update Paws PAWS_VERSION build-paws-al2023.sh
