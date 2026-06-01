# github.com/d0707de7/takserver

## Overview

TAK Server v5.7 built from source using Nix, deployed to Kubernetes or NixOS.

Source code: <https://github.com/TAK-Product-Center/Server>

## Tasks

### nix-build

Build TAK Server and Docker image from source using Nix.

```bash
nix build .#takserver-image
echo "Image built: ./result"
echo "To load on the target machine:"
echo "  ./result | sudo nerdctl --namespace k8s.io load"
```

### images-load

Interactive: true

Load the nix-built TAK Server image into the k8s containerd namespace.

```bash
./result | sudo nerdctl --namespace k8s.io load
```

### kubectl-apply

Interactive: true

Deploy TAK Server and database to Kubernetes.

Ensure the namespace and secret exist first:
- `kubectl apply -f k8s/namespace.yaml`
- Create the secret from `k8s/secret.yaml.example` (edit values first).

```bash
kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/database.yaml
kubectl apply -f k8s/server.yaml
```

### discover-tak-host

Interactive: true

Discover the TAK server LoadBalancer address once per session.

This task prints shell exports you can paste into your terminal, e.g.

export TAK_HOST=...
export TAK_SERVER_NAME=...

`TAK_SERVER_NAME` is used as TLS SNI. If you don't set it, the takcli tasks will default it to `TAK_HOST`.

```bash
set -euo pipefail

TAK_HOST=$(kubectl -n takserver get service takserver-service -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}')
if [ -z "${TAK_HOST:-}" ]; then
  echo "ERROR: takserver-service has no LoadBalancer ingress yet."
  echo "Either wait for it, or set TAK_HOST manually (public IP/DNS)."
  exit 1
fi

# Best-effort: use the certificate CN as SNI.
TAK_SERVER_NAME=$(kubectl -n takserver exec deployment/takserver -- bash -lc "openssl x509 -in /opt/tak/certs/files/takserver.pem -noout -subject | sed -nE 's/.*CN[[:space:]]*=[[:space:]]*([^,/]+).*/\\1/p'" || true)

echo "export TAK_HOST=$TAK_HOST"
if [ -n "${TAK_SERVER_NAME:-}" ]; then
  echo "export TAK_SERVER_NAME=$TAK_SERVER_NAME"
else
  echo "# Optional: set TAK_SERVER_NAME for TLS SNI (defaults to TAK_HOST)."
fi
```

### grant-admin

Interactive: true

Grant admin privileges to the webadmin certificate. Run this after the server is running.

```bash
kubectl -n takserver exec -it deployment/takserver -- java -jar /opt/tak/utils/UserManager.jar certmod -A /opt/tak/certs/files/webadmin.pem
```

### export-cert

Interactive: true

Export the webadmin certificate and root CA to install in your browser. The password is 'atakatak'.

```bash
TAK_POD=$(kubectl -n takserver get pod -l app=takserver -o jsonpath='{.items[0].metadata.name}')
kubectl -n takserver cp $TAK_POD:/opt/tak/certs/files/webadmin.p12 ./webadmin.p12
kubectl -n takserver cp $TAK_POD:/opt/tak/certs/files/root-ca.pem ./root-ca.pem
echo "Certificate exported to ./webadmin.p12"
echo "Root CA exported to ./root-ca.pem"
echo ""
echo "1. Import root-ca.pem into macOS Keychain and set to 'Always Trust'"
echo "2. Import webadmin.p12 into macOS Keychain. Password: atakatak"
```

### trust-root-ca

Interactive: true

Import and trust the root CA certificate in macOS Keychain.

```bash
security add-trusted-cert -d -r trustRoot -k ~/Library/Keychains/login.keychain-db ./root-ca.pem
echo "Root CA has been trusted in your keychain"
```

### create-admin-user

Interactive: true

Create an admin user for web login. Port 8446 requires username/password authentication.
Password must be 15+ chars with uppercase, lowercase, number, and special character.

```bash
kubectl -n takserver exec -it deployment/takserver -- java -jar /opt/tak/utils/UserManager.jar usermod -A -p 'TakAdmin123!@#$' admin
echo "Created user 'admin' with password 'TakAdmin123!@#$'"
```

### access-site

Interactive: true

Access the system. Use username 'admin' and password 'TakAdmin123!@#$' (or your custom password).

```bash
TAK_IP=$(kubectl -n takserver get service takserver-service -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
open https://$TAK_IP:8446
```

### create-itak-datapackage

Interactive: true
Inputs: DEVICE_NAME

Create a data package (zip file) for importing into iTAK or ATAK.
The DEVICE_NAME will be used as the client certificate name (e.g., 'itak-device1' or 'phone-alice').

IMPORTANT:

- iTAK uses the truststore you include in the zip to trust the server.
- If you also want Safari / other iOS apps to trust your PKI, install and trust the root CA on iOS.

```bash
set -euo pipefail

TAK_POD=$(kubectl -n takserver get pod -l app=takserver -o jsonpath='{.items[0].metadata.name}')

# The LoadBalancer may publish an IP or a hostname.
TAK_HOST=$(kubectl -n takserver get service takserver-service -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}')
if [ -z "${TAK_HOST:-}" ]; then
  echo "ERROR: takserver-service has no LoadBalancer ingress yet."
  echo "Either wait for it, or set TAK_HOST manually (public IP/DNS):"
  echo "  TAK_HOST=example.com"
  exit 1
fi

# Export root CA certificate (optional, for iOS trust outside iTAK)
kubectl -n takserver cp $TAK_POD:/opt/tak/certs/files/root-ca.pem ./root-ca.pem

# Determine which CA the server is configured to trust for client certificates.
SERVER_TRUSTSTORE_BASENAME=$(kubectl -n takserver exec deployment/takserver -- bash -lc "grep -oE 'truststoreFile=\"[^\"]+\"' /opt/tak/CoreConfig.xml | head -n1 | sed -E 's/.*\/(truststore-[^\.]+)\.[^\"]+\"/\1/'")
if [ -z "${SERVER_TRUSTSTORE_BASENAME:-}" ]; then
  echo "ERROR: Could not determine truststoreFile from /opt/tak/CoreConfig.xml"
  exit 1
fi
CLIENT_CA_NAME=${SERVER_TRUSTSTORE_BASENAME#truststore-}

# Delete existing certificate if it exists (avoid overwrite prompts)
kubectl -n takserver exec deployment/takserver -- bash -lc "rm -f /opt/tak/certs/files/$DEVICE_NAME.* 2>/dev/null || true"

# Create a client certificate that matches the server's signing CA.
# This MUST match the CA in CoreConfig.xml truststoreFile, otherwise the server may reject the client.
kubectl -n takserver exec deployment/takserver -- env CLIENT_CA_NAME="$CLIENT_CA_NAME" bash -lc '
  set -euo pipefail
  DEVICE_NAME="'"$DEVICE_NAME"'"
  cd /opt/tak/certs

  # Temporarily swap ca.pem/ca-do-not-share.key/ca-trusted.pem so makeCert.sh signs with the CA
  # that the server trusts for client authentication.
  if [ -z "${CLIENT_CA_NAME:-}" ]; then
    echo "ERROR: CLIENT_CA_NAME is empty"
    exit 1
  fi

  # Resolve CA file names. The truststore name (e.g. "root") may not match the CA file naming
  # convention (e.g. "root-ca.pem", "root-ca-do-not-share.key") produced by makeRootCa.sh.
  CA_PEM="" CA_KEY=""
  for candidate in "${CLIENT_CA_NAME}" "${CLIENT_CA_NAME}-ca"; do
    if [ -f "/opt/tak/certs/files/${candidate}.pem" ]; then
      CA_PEM="/opt/tak/certs/files/${candidate}.pem"
      # Key may be named .key or -do-not-share.key.
      if [ -f "/opt/tak/certs/files/${candidate}.key" ]; then
        CA_KEY="/opt/tak/certs/files/${candidate}.key"
      elif [ -f "/opt/tak/certs/files/${candidate}-do-not-share.key" ]; then
        CA_KEY="/opt/tak/certs/files/${candidate}-do-not-share.key"
      fi
      CA_TRUSTED="/opt/tak/certs/files/${candidate}-trusted.pem"
      break
    fi
  done
  if [ -z "$CA_PEM" ] || [ -z "$CA_KEY" ]; then
    echo "ERROR: Could not find CA files for CLIENT_CA_NAME=${CLIENT_CA_NAME}"
    echo "Looked for: ${CLIENT_CA_NAME}.pem, ${CLIENT_CA_NAME}-ca.pem"
    ls -la /opt/tak/certs/files | sed -n "1,200p"
    exit 1
  fi

  cp /opt/tak/certs/files/ca.pem /opt/tak/certs/files/ca.pem.backup
  cp /opt/tak/certs/files/ca-do-not-share.key /opt/tak/certs/files/ca-do-not-share.key.backup
  cp /opt/tak/certs/files/ca-trusted.pem /opt/tak/certs/files/ca-trusted.pem.backup
  trap "mv -f /opt/tak/certs/files/ca.pem.backup /opt/tak/certs/files/ca.pem; mv -f /opt/tak/certs/files/ca-do-not-share.key.backup /opt/tak/certs/files/ca-do-not-share.key; mv -f /opt/tak/certs/files/ca-trusted.pem.backup /opt/tak/certs/files/ca-trusted.pem" EXIT

  cp "$CA_PEM" /opt/tak/certs/files/ca.pem
  cp "$CA_KEY" /opt/tak/certs/files/ca-do-not-share.key
  if [ -f "$CA_TRUSTED" ]; then
    cp "$CA_TRUSTED" /opt/tak/certs/files/ca-trusted.pem
  fi

  # Sanity-check that ca.pem and ca-do-not-share.key actually match before signing.
  # Note: in some TAK setups, CA keys are encrypted with CAPASS (default: atakatak).
  CA_CERT=/opt/tak/certs/files/ca.pem
  CA_KEY=/opt/tak/certs/files/ca-do-not-share.key
  if ! openssl x509 -in "$CA_CERT" -noout >/dev/null 2>&1; then
    echo "ERROR: $CA_CERT is not a valid X.509 certificate."
    exit 1
  fi
  PASS_ARG=(-passin "pass:${CAPASS:-atakatak}")
  if ! openssl pkey -in "$CA_KEY" "${PASS_ARG[@]}" -noout >/dev/null 2>&1; then
    echo "ERROR: $CA_KEY is not a valid private key, or the passphrase is wrong."
    echo "Tried CAPASS=${CAPASS:-atakatak}. If you used a different CAPASS when generating certs, set it before running this task."
    exit 1
  fi
  CERT_PUB_HASH=$(openssl x509 -in "$CA_CERT" -pubkey -noout \
    | openssl pkey -pubin -outform DER \
    | openssl dgst -sha256 \
    | sed -E "s/^.*= //")
  KEY_PUB_HASH=$(openssl pkey -in "$CA_KEY" "${PASS_ARG[@]}" -pubout -outform DER \
    | openssl dgst -sha256 \
    | sed -E "s/^.*= //")
  if [ "$CERT_PUB_HASH" != "$KEY_PUB_HASH" ]; then
    echo "ERROR: CA certificate and CA private key do not match:"
    echo "  cert: $CA_CERT"
    echo "  key:  $CA_KEY"
    echo "This usually means certs were regenerated inconsistently (e.g., rerunning the cert job without clearing the PVC)."
    echo "Suggested fix: wipe the takserver-data PVC contents and redeploy takserver."
    exit 1
  fi

  STATE=XX CITY=XX ORGANIZATIONAL_UNIT=TAK CAPASS="${CAPASS:-atakatak}" ./makeCert.sh client "$DEVICE_NAME"

  if [ ! -f "/opt/tak/certs/files/${DEVICE_NAME}.pem" ] || [ ! -f "/opt/tak/certs/files/${DEVICE_NAME}.p12" ]; then
    echo "ERROR: Client cert generation did not produce expected files for ${DEVICE_NAME}."
    ls -la /opt/tak/certs/files | sed -n "1,200p"
    exit 1
  fi
'

# Enroll the client certificate with the server
kubectl -n takserver exec deployment/takserver -- bash -lc "test -f /opt/tak/certs/files/$DEVICE_NAME.pem"
kubectl -n takserver exec -it deployment/takserver -- java -jar /opt/tak/utils/UserManager.jar certmod -A /opt/tak/certs/files/$DEVICE_NAME.pem

# Determine which truststore iTAK should use to trust the SERVER certificate.
# This must match the issuer of takserver.pem.
SERVER_ISSUER_CN=$(kubectl -n takserver exec deployment/takserver -- bash -lc "openssl x509 -in /opt/tak/certs/files/takserver.pem -noout -issuer | sed -nE 's/.*CN[[:space:]]*=[[:space:]]*([^,/]+).*/\\1/p'")
if [ -z "${SERVER_ISSUER_CN:-}" ]; then
  echo "ERROR: Could not determine takserver.pem issuer CN."
  exit 1
fi

ITAK_TRUSTSTORE_BASENAME="truststore-${SERVER_ISSUER_CN}"
if [ "${SERVER_ISSUER_CN}" = "TAK-ROOT-CA" ]; then
  ITAK_TRUSTSTORE_BASENAME=truststore-root
fi

# Prefer PKCS#12 for iTAK. If only JKS exists, convert it.
kubectl -n takserver exec deployment/takserver -- env TS_BASE="$ITAK_TRUSTSTORE_BASENAME" bash -lc '
  set -euo pipefail
  cd /opt/tak/certs/files
  if [ -f "${TS_BASE}.p12" ]; then
    exit 0
  fi
  if [ ! -f "${TS_BASE}.jks" ]; then
    echo "ERROR: Neither ${TS_BASE}.p12 nor ${TS_BASE}.jks exists in /opt/tak/certs/files"
    exit 1
  fi
  keytool -importkeystore -noprompt \
    -srckeystore "${TS_BASE}.jks" -srcstoretype JKS -srcstorepass atakatak \
    -destkeystore "${TS_BASE}.p12" -deststoretype PKCS12 -deststorepass atakatak
'

kubectl -n takserver cp $TAK_POD:/opt/tak/certs/files/${ITAK_TRUSTSTORE_BASENAME}.p12 ./${ITAK_TRUSTSTORE_BASENAME}.p12
kubectl -n takserver cp $TAK_POD:/opt/tak/certs/files/$DEVICE_NAME.p12 ./$DEVICE_NAME.p12

# Create config.pref file with server connection details
# For iTAK: files must be in zip root, use cert/ prefix in paths (iTAK auto-copies to cert dir)
cat > config.pref << EOF
<?xml version='1.0' standalone='yes'?>
<preferences>
  <preference version="1" name="cot_streams">
    <entry key="count" class="class java.lang.Integer">1</entry>
    <entry key="description0" class="class java.lang.String">TAK Server</entry>
    <entry key="enabled0" class="class java.lang.Boolean">true</entry>
    <entry key="connectString0" class="class java.lang.String">$TAK_HOST:8089:ssl</entry>
  </preference>
  <preference version="1" name="com.atakmap.app_preferences">
    <entry key="displayServerConnectionWidget" class="class java.lang.Boolean">true</entry>
    <entry key="caLocation" class="class java.lang.String">cert/${ITAK_TRUSTSTORE_BASENAME}.p12</entry>
    <entry key="caPassword" class="class java.lang.String">atakatak</entry>
    <entry key="clientPassword" class="class java.lang.String">atakatak</entry>
    <entry key="certificateLocation" class="class java.lang.String">cert/$DEVICE_NAME.p12</entry>
    <entry key="locationCallsign" class="class java.lang.String">$DEVICE_NAME</entry>
    <entry key="locationTeam" class="class java.lang.String">Blue</entry>
    <entry key="atakRoleType" class="class java.lang.String">Team Member</entry>
  </preference>
</preferences>
EOF

# Create zip file with all files in the root (iTAK requirement)
zip $DEVICE_NAME-itak.zip ${ITAK_TRUSTSTORE_BASENAME}.p12 $DEVICE_NAME.p12 config.pref

# Clean up
rm config.pref ${ITAK_TRUSTSTORE_BASENAME}.p12 $DEVICE_NAME.p12

echo ""
echo "======================================================================"
echo "Files created:"
echo "  - $DEVICE_NAME-itak.zip (iTAK data package)"
echo "  - root-ca.pem (install on iOS first)"
echo ""
echo "ZIP contents (all in root, per iTAK requirements):"
echo "  - ${ITAK_TRUSTSTORE_BASENAME}.p12 (CA that issued takserver.pem)"
echo "  - $DEVICE_NAME.p12 (client certificate)"
echo "  - config.pref (server connection config)"
echo ""
echo "INSTALLATION STEPS:"
echo "  1. Transfer root-ca.pem to iOS and install as profile"
echo "  2. Settings -> General -> About -> Certificate Trust Settings"
echo "     -> Enable 'Full Trust' for the root CA"
echo "  3. Transfer $DEVICE_NAME-itak.zip to iOS device"
echo "  4. Open iTAK -> Settings -> Network Preferences -> Servers"
echo "  5. Tap '+' -> Upload Server Package -> Select the zip file"
echo "  6. iTAK will prompt for certificate passwords (atakatak)"
echo ""
echo "IMPORTANT:"
echo "  - Truststore must match server's truststoreFile in CoreConfig.xml"
echo "  - Files in zip root (no subdirectories) per iTAK requirements"
echo "  - cert/ prefix in config paths tells iTAK where to copy certificates"
echo ""
echo "TROUBLESHOOTING:"
echo "  - Ensure root CA is trusted: Settings -> General -> About -> Certificate Trust"
echo "  - Check server logs: kubectl -n takserver exec deployment/takserver -- tail -f /opt/tak/logs/takserver-messaging.log"
echo "  - Check iTAK logs: Settings -> About -> View Logs"
echo ""
echo "Certificate password: atakatak"
```

### create-takcli-cert

Interactive: true

Create a TAK client certificate for the Go CLI tool (takcli), inside the running TAK server, and export the PEM files locally.

TL;DR:

- Create the cert: `xc create-takcli-cert` (defaults to TAKCLI_NAME=takcli)
- Send one point: `xc takcli-send-once LAT=... LON=...`
- Receive CoT: `xc takcli-receive`

Optional: set `TAKCLI_NAME` to create/use a different identity.

Outputs (local files):

- ./takcli/root-ca.pem (for verifying the server certificate)
- ./takcli/$TAKCLI_NAME.p12 (client PKCS#12 bundle; password: atakatak)
- ./takcli/$TAKCLI_NAME.pem (client certificate, PEM)
- ./takcli/$TAKCLI_NAME.key (client private key, PEM, unencrypted)

```bash
set -euo pipefail

TAKCLI_NAME=${TAKCLI_NAME:-takcli}

TAK_POD=$(kubectl -n takserver get pod -l app=takserver -o jsonpath='{.items[0].metadata.name}')
mkdir -p ./takcli

# Determine which CA the server is configured to trust for client certificates.
SERVER_TRUSTSTORE_BASENAME=$(kubectl -n takserver exec deployment/takserver -- bash -lc "grep -oE 'truststoreFile=\"[^\"]+\"' /opt/tak/CoreConfig.xml | head -n1 | sed -E 's/.*\/(truststore-[^\.]+)\.[^\"]+\"/\1/'")
if [ -z "${SERVER_TRUSTSTORE_BASENAME:-}" ]; then
  echo "ERROR: Could not determine truststoreFile from /opt/tak/CoreConfig.xml"
  exit 1
fi
CLIENT_CA_NAME=${SERVER_TRUSTSTORE_BASENAME#truststore-}

# If you used a non-default CAPASS when generating certs, export it before running this task.
CAPASS_LOCAL=${CAPASS:-atakatak}

# Delete existing certificate if it exists (avoid overwrite prompts)
kubectl -n takserver exec deployment/takserver -- bash -lc "rm -f /opt/tak/certs/files/$TAKCLI_NAME.* 2>/dev/null || true"

# Create a client certificate that matches the CA in CoreConfig.xml truststoreFile (required for client auth).
kubectl -n takserver exec deployment/takserver -- env CLIENT_CA_NAME="$CLIENT_CA_NAME" CAPASS="$CAPASS_LOCAL" bash -lc '
  set -euo pipefail
  DEVICE_NAME="'"$TAKCLI_NAME"'"
  cd /opt/tak/certs

  CA_PEM="" CA_KEY=""
  for candidate in "${CLIENT_CA_NAME}" "${CLIENT_CA_NAME}-ca"; do
    if [ -f "/opt/tak/certs/files/${candidate}.pem" ]; then
      CA_PEM="/opt/tak/certs/files/${candidate}.pem"
      if [ -f "/opt/tak/certs/files/${candidate}.key" ]; then
        CA_KEY="/opt/tak/certs/files/${candidate}.key"
      elif [ -f "/opt/tak/certs/files/${candidate}-do-not-share.key" ]; then
        CA_KEY="/opt/tak/certs/files/${candidate}-do-not-share.key"
      fi
      CA_TRUSTED="/opt/tak/certs/files/${candidate}-trusted.pem"
      break
    fi
  done
  if [ -z "$CA_PEM" ] || [ -z "$CA_KEY" ]; then
    echo "ERROR: Could not find CA files for CLIENT_CA_NAME=${CLIENT_CA_NAME}"
    echo "Looked for: ${CLIENT_CA_NAME}.pem, ${CLIENT_CA_NAME}-ca.pem"
    ls -la /opt/tak/certs/files | sed -n "1,200p"
    exit 1
  fi

  cp /opt/tak/certs/files/ca.pem /opt/tak/certs/files/ca.pem.backup
  cp /opt/tak/certs/files/ca-do-not-share.key /opt/tak/certs/files/ca-do-not-share.key.backup
  cp /opt/tak/certs/files/ca-trusted.pem /opt/tak/certs/files/ca-trusted.pem.backup
  trap "mv -f /opt/tak/certs/files/ca.pem.backup /opt/tak/certs/files/ca.pem; mv -f /opt/tak/certs/files/ca-do-not-share.key.backup /opt/tak/certs/files/ca-do-not-share.key; mv -f /opt/tak/certs/files/ca-trusted.pem.backup /opt/tak/certs/files/ca-trusted.pem" EXIT

  cp "$CA_PEM" /opt/tak/certs/files/ca.pem
  cp "$CA_KEY" /opt/tak/certs/files/ca-do-not-share.key
  if [ -f "$CA_TRUSTED" ]; then
    cp "$CA_TRUSTED" /opt/tak/certs/files/ca-trusted.pem
  fi

  STATE=XX CITY=XX ORGANIZATIONAL_UNIT=TAK CAPASS="${CAPASS}" ./makeCert.sh client "$DEVICE_NAME"

  if [ ! -f "/opt/tak/certs/files/${DEVICE_NAME}.pem" ] || [ ! -f "/opt/tak/certs/files/${DEVICE_NAME}.key" ]; then
    echo "ERROR: Client cert generation did not produce expected files for ${DEVICE_NAME}."
    ls -la /opt/tak/certs/files | sed -n "1,200p"
    exit 1
  fi
'

# Enroll the client certificate with the server (adds it to users DB)
kubectl -n takserver exec -it deployment/takserver -- java -jar /opt/tak/utils/UserManager.jar certmod -A /opt/tak/certs/files/$TAKCLI_NAME.pem

# Export files locally
kubectl -n takserver cp $TAK_POD:/opt/tak/certs/files/root-ca.pem ./takcli/root-ca.pem
kubectl -n takserver cp $TAK_POD:/opt/tak/certs/files/$TAKCLI_NAME.p12 ./takcli/$TAKCLI_NAME.p12

# Extract a Go-friendly PEM keypair (unencrypted PEM) from the PKCS#12 bundle.
# On OpenSSL 3 (common on Nix), older PKCS#12 files can use legacy ciphers (eg RC2-40-CBC),
# so we add -legacy.
openssl pkcs12 -legacy -in ./takcli/$TAKCLI_NAME.p12 -passin pass:atakatak -clcerts -nokeys -out ./takcli/$TAKCLI_NAME.pem
openssl pkcs12 -legacy -in ./takcli/$TAKCLI_NAME.p12 -passin pass:atakatak -nocerts -nodes -out ./takcli/$TAKCLI_NAME.key
chmod 600 ./takcli/$TAKCLI_NAME.key || true

echo ""
echo "Files created:"
echo "  - ./takcli/root-ca.pem"
echo "  - ./takcli/$TAKCLI_NAME.p12"
echo "  - ./takcli/$TAKCLI_NAME.pem"
echo "  - ./takcli/$TAKCLI_NAME.key"
echo ""
echo "Next: run takcli tasks (takcli-send-once / takcli-send-track / takcli-receive)."
```

### takcli-send-once

Interactive: true
Inputs: TAK_HOST, LAT, LON

Send a single CoT point to the TAK server (should appear on the map as a contact/point).

```bash
set -euo pipefail

TAKCLI_NAME=${TAKCLI_NAME:-takcli}

: "${TAK_HOST:?Set TAK_HOST first (run xc discover-tak-host, then export TAK_HOST=...)}"
TAK_SERVER_NAME=${TAK_SERVER_NAME:-$TAK_HOST}

test -f ./takcli/root-ca.pem
test -f ./takcli/$TAKCLI_NAME.pem
test -f ./takcli/$TAKCLI_NAME.key

go run . send \
  --tls-endpoint "$TAK_HOST:8089" \
  --tls-server-name "$TAK_SERVER_NAME" \
  --tls-ca-file ./takcli/root-ca.pem \
  --tls-cert-file ./takcli/$TAKCLI_NAME.pem \
  --tls-key-file ./takcli/$TAKCLI_NAME.key \
  --uid "$TAKCLI_NAME" \
  --callsign "$TAKCLI_NAME" \
  --lat="$LAT" \
  --lon="$LON" \
  --count 1
```

### takcli-send-track

Interactive: true
Inputs: TAK_HOST, LAT, LON, COURSE, SPEED

Send repeated CoT updates to simulate movement.

```bash
set -euo pipefail

TAKCLI_NAME=${TAKCLI_NAME:-takcli}

: "${TAK_HOST:?Set TAK_HOST first (run xc discover-tak-host, then export TAK_HOST=...)}"
TAK_SERVER_NAME=${TAK_SERVER_NAME:-$TAK_HOST}

test -f ./takcli/root-ca.pem
test -f ./takcli/$TAKCLI_NAME.pem
test -f ./takcli/$TAKCLI_NAME.key

go run . send \
  --tls-endpoint "$TAK_HOST:8089" \
  --tls-server-name "$TAK_SERVER_NAME" \
  --tls-ca-file ./takcli/root-ca.pem \
  --tls-cert-file ./takcli/$TAKCLI_NAME.pem \
  --tls-key-file ./takcli/$TAKCLI_NAME.key \
  --uid "$TAKCLI_NAME" \
  --callsign "$TAKCLI_NAME" \
  --lat="$LAT" \
  --lon="$LON" \
  --course="$COURSE" \
  --speed="$SPEED" \
  --interval 5s
```

### takcli-receive

Interactive: true
Inputs: TAK_HOST

Connect to the TAK server and print received CoT events to stdout.

```bash
set -euo pipefail

TAKCLI_NAME=${TAKCLI_NAME:-takcli}

: "${TAK_HOST:?Set TAK_HOST first (run xc discover-tak-host, then export TAK_HOST=...)}"
TAK_SERVER_NAME=${TAK_SERVER_NAME:-$TAK_HOST}

test -f ./takcli/root-ca.pem
test -f ./takcli/$TAKCLI_NAME.pem
test -f ./takcli/$TAKCLI_NAME.key

go run . receive \
  --tls-endpoint "$TAK_HOST:8089" \
  --tls-server-name "$TAK_SERVER_NAME" \
  --tls-ca-file ./takcli/root-ca.pem \
  --tls-cert-file ./takcli/$TAKCLI_NAME.pem \
  --tls-key-file ./takcli/$TAKCLI_NAME.key
```

### reconfigure-itak

After redeployment, existing iTAK devices need updated certificates because the server CA is regenerated.

Steps:
1. Generate new client certificates: `xc create-itak-datapackage DEVICE_NAME=<device>`
2. On each iOS device: Settings > General > VPN and Device Management > remove the old root CA profile
3. Transfer and install the new `root-ca.pem` as a profile on iOS
4. Settings > General > About > Certificate Trust Settings > enable full trust for the new root CA
5. In iTAK: Settings > Network Preferences > Servers > remove the old server entry
6. Import the new data package zip file
7. Enter certificate password when prompted (default: `atakatak`)

```bash
echo "See the steps above. Run 'xc create-itak-datapackage DEVICE_NAME=<device>' for each device."
```

### logs

Interactive: true

```bash
kubectl -n takserver exec -it deployment/takserver -- tail -f /opt/tak/logs/takserver.log
```

### logs-db

Interactive: true

```bash
kubectl -n takserver logs deployment/takserver-db -f
```
