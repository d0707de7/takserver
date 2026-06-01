#!/usr/bin/env bash

set -e

TAK=/opt/tak
CONFIG=${TAK}/data/CoreConfig.xml
TAKIGNITECONFIG=${TAK}/data/TAKIgniteConfig.xml
CONFIG_PID=null
MESSAGING_PID=null
API_PID=null
PM_PID=null
RETENTION_PID=null

check_env_var() {
  if [ -z "${!1}" ]; then
    echo "ERROR: $1 must be set for $2" >&2
    exit 1
  fi
}

shutdown() {
  echo "Shutting down TAK Server..."
  [ "$CONFIG_PID" != null ] && kill "$CONFIG_PID" 2>/dev/null
  [ "$MESSAGING_PID" != null ] && kill "$MESSAGING_PID" 2>/dev/null
  [ "$API_PID" != null ] && kill "$API_PID" 2>/dev/null
  [ "$PM_PID" != null ] && kill "$PM_PID" 2>/dev/null
  [ "$RETENTION_PID" != null ] && kill "$RETENTION_PID" 2>/dev/null
  wait
}

trap shutdown SIGINT SIGTERM

check_env_var POSTGRES_DB "the database connection"
check_env_var POSTGRES_USER "the database connection"
check_env_var POSTGRES_PASSWORD "the database connection"
check_env_var CA_NAME "the Certificate Authority name"
check_env_var CA_PASS "the Certificate Authority password"
check_env_var STATE "Certificate Authority generation"
check_env_var CITY "Certificate Authority generation"
check_env_var ORGANIZATION "Certificate Authority generation"
check_env_var ORGANIZATIONAL_UNIT "Certificate Authority generation"
check_env_var ADMIN_CERT_NAME "the TAKServer management certificate"
check_env_var ADMIN_CERT_PASS "the TAKServer management certificate password"
check_env_var TAKSERVER_CERT_PASS "the TAKServer instance certificate password"

# --- Seed initial certificate data ---
if [ ! -d "${TAK}/data/certs" ]; then
  mkdir -p "${TAK}/data/certs"
fi
if [ -z "$(ls -A "${TAK}/data/certs" 2>/dev/null)" ]; then
  echo "Copying initial certificate configuration"
  cp -R "${TAK}/certs/"* "${TAK}/data/certs/"
else
  echo "Using existing certificates"
fi

# Move original certs and symlink to data volume.
if [ ! -L "${TAK}/certs" ] || [ "$(readlink "${TAK}/certs")" != "${TAK}/data/certs" ]; then
  rm -rf "${TAK}/certs.bak"
  mv "${TAK}/certs" "${TAK}/certs.bak" 2>/dev/null || true
  ln -sf "${TAK}/data/certs" "${TAK}/certs"
fi

# --- Seed CoreConfig.xml ---
if [ ! -f "$CONFIG" ]; then
  echo "Seeding CoreConfig.xml from example"
  cp "${TAK}/CoreConfig.example.xml" "$CONFIG"

  DB_URL="jdbc:postgresql://takserver-db:5432/${POSTGRES_DB}"
  sed -i "s|url=\"jdbc:postgresql://[^\"]*\"|url=\"${DB_URL}\"|" "$CONFIG"
  sed -i "s|username=\"martiuser\"|username=\"${POSTGRES_USER}\"|" "$CONFIG"
  sed -i "s|password=\"\"|password=\"${POSTGRES_PASSWORD}\"|" "$CONFIG"

  sed -i "s|keystorePass=\"atakatak\"|keystorePass=\"${TAKSERVER_CERT_PASS}\"|g" "$CONFIG"
  sed -i "s|truststorePass=\"atakatak\"|truststorePass=\"${CA_PASS}\"|g" "$CONFIG"
else
  echo "Using existing CoreConfig.xml"
fi

# --- Seed TAKIgniteConfig.xml ---
if [ ! -f "$TAKIGNITECONFIG" ]; then
  cp "${TAK}/TAKIgniteConfig.example.xml" "$TAKIGNITECONFIG"
fi

# Symlink config files into the working directory so the Java processes
# find them (LocalConfiguration.java looks for CoreConfig.xml in cwd).
ln -sf "${TAK}/data/CoreConfig.xml" "${TAK}/CoreConfig.xml"
ln -sf "${TAK}/data/TAKIgniteConfig.xml" "${TAK}/TAKIgniteConfig.xml"

# --- Generate certificates ---
cd "${TAK}/certs"

if [ ! -f files/root-ca.pem ]; then
  CAPASS="${CA_PASS}" bash makeRootCa.sh --ca-name "${CA_NAME}"
else
  echo "Using existing root CA"
fi

if [ ! -f files/intermediate-signing.jks ]; then
  echo "Making new signing certificate"
  export CAPASS="${CA_PASS}"
  yes | bash makeCert.sh ca intermediate
else
  echo "Using existing intermediate CA certificate"
fi

if [ ! -f files/takserver.pem ]; then
  CAPASS="${CA_PASS}" PASS="${TAKSERVER_CERT_PASS}" bash makeCert.sh server takserver
else
  echo "Using existing takserver certificate"
fi

if [ ! -f "files/${ADMIN_CERT_NAME}.pem" ]; then
  CAPASS="${CA_PASS}" PASS="${ADMIN_CERT_PASS}" bash makeCert.sh client "${ADMIN_CERT_NAME}"
else
  echo "Using existing ${ADMIN_CERT_NAME} certificate"
fi

chmod -R 777 "${TAK}/data/"

# --- Wait for database and run schema migration ---
echo "Waiting for database..."
until java -jar "${TAK}/db-utils/SchemaManager.jar" \
  -url "jdbc:postgresql://takserver-db:5432/${POSTGRES_DB}" \
  -user "${POSTGRES_USER}" \
  -password "${POSTGRES_PASSWORD}" \
  upgrade 2>&1; do
  echo "Database not ready, retrying in 5s..."
  sleep 5
done
echo "Schema migration complete"

# --- Source JVM configuration ---
cd "${TAK}"
. ./setenv.sh

# --- Start TAK processes with consolelog profile for stdout logging ---
PROFILES_BASE="consolelog"

# The messaging process hosts the embedded Ignite server node. Start it
# first and wait for the discovery port before launching the config and
# API processes, which connect as Ignite clients.
java -jar -Xmx"${MESSAGING_MAX_HEAP}"m \
  -Dspring.profiles.active="messaging,${PROFILES_BASE}" \
  takserver.war &
MESSAGING_PID=$!

echo "Waiting for Ignite discovery port..."
until bash -c "echo >/dev/tcp/127.0.0.1/47500" 2>/dev/null; do
  sleep 2
done
echo "Ignite cluster ready"

java -jar -Xmx"${CONFIG_MAX_HEAP}"m \
  -Dspring.profiles.active="config,${PROFILES_BASE}" \
  takserver.war &
CONFIG_PID=$!

java -jar -Xmx"${API_MAX_HEAP}"m \
  -Dspring.profiles.active="api,${PROFILES_BASE}" \
  -Dkeystore.pkcs12.legacy \
  takserver.war &
API_PID=$!

java -jar -Xmx"${PLUGIN_MANAGER_MAX_HEAP}"m \
  -Dloader.path=WEB-INF/lib-provided,WEB-INF/lib,WEB-INF/classes,file:lib/ \
  takserver-pm.jar &
PM_PID=$!

# The retention service connects to the Ignite cluster and calls the API
# process's RetentionQueryService. It blocks at startup until the service
# is available, so it is safe to start immediately.
java -jar -Xmx"${RETENTION_MAX_HEAP}"m takserver-retention.jar &
RETENTION_PID=$!

# --- Add admin user after startup ---
sleep 60
echo "Adding admin user..."
export TAKCL_CORECONFIG_PATH="${CONFIG}"
export TAKCL_TAKIGNITECONFIG_PATH="${TAKIGNITECONFIG}"
java -jar "${TAK}/utils/UserManager.jar" \
  certmod -A "${TAK}/certs/files/${ADMIN_CERT_NAME}.pem" || true
echo "Admin user added"

# Wait for any process to exit.
wait -n "$CONFIG_PID" "$MESSAGING_PID" "$API_PID" "$PM_PID" "$RETENTION_PID"
