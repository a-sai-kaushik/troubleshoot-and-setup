#!/usr/bin/env bash
# ==============================================================================
# DevOps Lab Setup Script v2 (Fault-Tolerant, Ubuntu)
# - Checks for required versions before installing each tool
# - Installs: Java 11 (default), Java 21 (for Jenkins), Maven 3.9.9,
#             Gradle 8.2.1, Ansible (latest), Jenkins (latest LTS)
# - Fault-tolerant: handles broken APT repos, Snap Jenkins conflicts,
#   sudo timeouts, network retries, Ubuntu 20.04 Java 21 fallback,
#   and Jenkins passwordless sudo + optional login reset.
# ==============================================================================

set -u

MAVEN_VERSION="3.9.9"
GRADLE_VERSION="8.2.1"
JAVA11_HOME="/usr/lib/jvm/java-11-openjdk-amd64"
JAVA21_HOME="/usr/lib/jvm/java-21-openjdk-amd64"

# Ensure /usr/local/bin takes precedence over /usr/bin in this session
export PATH="/usr/local/bin:$PATH"

# Track status of each component
STATUS_PREREQS="PENDING"
STATUS_JAVA11="PENDING"
STATUS_JAVA21="PENDING"
STATUS_MAVEN="PENDING"
STATUS_GRADLE="PENDING"
STATUS_ANSIBLE="PENDING"
STATUS_JENKINS="PENDING"

# ------------------------------------------------------------------------------
# Keep sudo alive & clean up temp files on exit
# ------------------------------------------------------------------------------
TMP_DIR="$(mktemp -d /tmp/devops-setup.XXXXXX)"
SUDO_KEEPALIVE_PID=""

cleanup() {
    rm -rf "$TMP_DIR"
    if [[ -n "$SUDO_KEEPALIVE_PID" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

echo "=============================================="
echo "   DevOps Lab Environment Setup (v2)"
echo "=============================================="
echo "[INFO] Requesting sudo privileges..."
if ! sudo -v; then
    echo "[ERROR] sudo authentication failed. Exiting."
    exit 1
fi

# Refresh sudo timestamp in the background every 60 seconds
(
    while true; do
        sleep 60
        sudo -n true 2>/dev/null || exit 0
    done
) &
SUDO_KEEPALIVE_PID=$!

# Helper: resilient wget with retries and timeouts
safe_wget() {
    local out_file="$1"
    local url="$2"
    rm -f "$out_file"
    wget --tries=3 --timeout=30 --retry-connrefused -q --show-progress -O "$out_file" "$url"
}

# Helper: run apt-get update once, ignoring unrelated broken third-party repos
APT_UPDATED=0
apt_update_once() {
    if [[ "$APT_UPDATED" -eq 0 ]]; then
        echo "[INFO] Updating apt package index..."
        if ! sudo apt-get update -y; then
            echo "[WARN] apt-get update reported warnings/errors (likely a broken third-party repo). Continuing..."
        fi
        APT_UPDATED=1
    fi
}

# ------------------------------------------------------------------------------
# 0. Basic Prerequisites
# ------------------------------------------------------------------------------
echo ""
echo "--- [0/6] Checking Basic Prerequisites ---"
MISSING_PKGS=()
for pkg in wget curl unzip tar fontconfig git ca-certificates; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
        MISSING_PKGS+=("$pkg")
    fi
done

if [[ "${#MISSING_PKGS[@]}" -gt 0 ]]; then
    echo "[INSTALL] Installing missing prerequisites: ${MISSING_PKGS[*]}"
    apt_update_once
    if sudo apt-get install -y "${MISSING_PKGS[@]}"; then
        STATUS_PREREQS="INSTALLED"
    else
        echo "[WARN] Some prerequisites failed to install."
        STATUS_PREREQS="PARTIAL/FAILED"
    fi
else
    echo "[OK] Basic prerequisites already installed."
    STATUS_PREREQS="OK (already installed)"
fi

# ------------------------------------------------------------------------------
# 1. Java 11 (Default for Lab Maven/Gradle Projects)
# ------------------------------------------------------------------------------
echo ""
echo "--- [1/6] Checking Java 11 ---"
if [[ -x "${JAVA11_HOME}/bin/java" ]]; then
    echo "[OK] OpenJDK 11 is already installed at ${JAVA11_HOME}."
    STATUS_JAVA11="OK (already installed)"
else
    echo "[INSTALL] Installing OpenJDK 11..."
    apt_update_once
    if sudo apt-get install -y openjdk-11-jdk; then
        STATUS_JAVA11="INSTALLED"
    else
        echo "[FAIL] Failed to install OpenJDK 11."
        STATUS_JAVA11="FAILED"
    fi
fi

# ------------------------------------------------------------------------------
# 2. Java 21 (Required by Latest Jenkins LTS, with Ubuntu 20.04 fallback)
# ------------------------------------------------------------------------------
echo ""
echo "--- [2/6] Checking Java 21 (for Jenkins) ---"
if [[ -x "${JAVA21_HOME}/bin/java" ]]; then
    echo "[OK] OpenJDK 21 is already installed at ${JAVA21_HOME}."
    STATUS_JAVA21="OK (already installed)"
elif [[ -x "/opt/jdk-21/bin/java" ]]; then
    JAVA21_HOME="/opt/jdk-21"
    echo "[OK] Temurin JDK 21 is already installed at ${JAVA21_HOME}."
    STATUS_JAVA21="OK (already installed)"
else
    apt_update_once
    if apt-cache show openjdk-21-jdk >/dev/null 2>&1; then
        echo "[INSTALL] Installing OpenJDK 21 via APT..."
        if sudo apt-get install -y openjdk-21-jdk; then
            STATUS_JAVA21="INSTALLED (APT)"
        else
            echo "[FAIL] APT install of OpenJDK 21 failed."
            STATUS_JAVA21="FAILED"
        fi
    else
        echo "[INFO] openjdk-21-jdk not in APT (older Ubuntu). Downloading Eclipse Temurin 21..."
        JDK21_TAR="${TMP_DIR}/temurin-21.tar.gz"
        JDK21_URL="https://api.adoptium.net/v3/binary/latest/21/ga/linux/x64/jdk/hotspot/normal/eclipse"
        if safe_wget "$JDK21_TAR" "$JDK21_URL"; then
            sudo rm -rf /opt/jdk-21
            sudo mkdir -p /opt/jdk-21
            if sudo tar -xzf "$JDK21_TAR" -C /opt/jdk-21 --strip-components=1; then
                JAVA21_HOME="/opt/jdk-21"
                echo "[DONE] Temurin JDK 21 installed to ${JAVA21_HOME}."
                STATUS_JAVA21="INSTALLED (Temurin)"
            else
                echo "[FAIL] Failed to extract Temurin JDK 21."
                STATUS_JAVA21="FAILED"
            fi
        else
            echo "[FAIL] Failed to download Temurin JDK 21."
            STATUS_JAVA21="FAILED"
        fi
    fi
fi

# Set Java 11 as the default system Java for terminal, Maven, and Gradle
if [[ -x "${JAVA11_HOME}/bin/java" ]]; then
    CURRENT_JAVA="$(java -version 2>&1 | head -n 1 || true)"
    if ! echo "$CURRENT_JAVA" | grep -q 'version "11\.'; then
        echo "[CONFIG] Setting Java 11 as default system Java..."
        sudo update-alternatives --set java "${JAVA11_HOME}/bin/java" >/dev/null 2>&1 || true
        sudo update-alternatives --set javac "${JAVA11_HOME}/bin/javac" >/dev/null 2>&1 || true
    fi
fi

# ------------------------------------------------------------------------------
# 3. Apache Maven 3.9.x
# ------------------------------------------------------------------------------
echo ""
echo "--- [3/6] Checking Maven 3.9 ---"
hash -r
if command -v mvn >/dev/null 2>&1 && mvn -version 2>&1 | grep -q "Apache Maven 3\.9\."; then
    echo "[OK] Maven 3.9 is already installed: $(mvn -version 2>&1 | head -n 1)"
    STATUS_MAVEN="OK (already installed)"
else
    echo "[INSTALL] Installing Apache Maven ${MAVEN_VERSION}..."
    MAVEN_TAR="${TMP_DIR}/apache-maven-${MAVEN_VERSION}-bin.tar.gz"
    MAVEN_URL="https://archive.apache.org/dist/maven/maven-3/${MAVEN_VERSION}/binaries/apache-maven-${MAVEN_VERSION}-bin.tar.gz"

    if safe_wget "$MAVEN_TAR" "$MAVEN_URL"; then
        sudo mkdir -p /opt/maven
        if sudo tar -xzf "$MAVEN_TAR" -C /opt/maven; then
            sudo ln -sfn "/opt/maven/apache-maven-${MAVEN_VERSION}/bin/mvn" /usr/local/bin/mvn
            sudo tee /etc/profile.d/maven.sh >/dev/null <<EOF
export MAVEN_HOME=/opt/maven/apache-maven-${MAVEN_VERSION}
export PATH=\$MAVEN_HOME/bin:\$PATH
EOF
            sudo chmod +x /etc/profile.d/maven.sh
            hash -r
            echo "[DONE] Maven ${MAVEN_VERSION} installed."
            STATUS_MAVEN="INSTALLED (${MAVEN_VERSION})"
        else
            echo "[FAIL] Failed to extract Maven archive."
            STATUS_MAVEN="FAILED"
        fi
    else
        echo "[FAIL] Failed to download Maven ${MAVEN_VERSION}."
        STATUS_MAVEN="FAILED"
    fi
fi

# ------------------------------------------------------------------------------
# 4. Gradle 8.2.x
# ------------------------------------------------------------------------------
echo ""
echo "--- [4/6] Checking Gradle 8.2 ---"
hash -r
if command -v gradle >/dev/null 2>&1 && gradle -v 2>&1 | grep -q "Gradle 8\.2"; then
    echo "[OK] Gradle 8.2 is already installed: $(gradle -v 2>&1 | grep '^Gradle ')"
    STATUS_GRADLE="OK (already installed)"
else
    echo "[INSTALL] Installing Gradle ${GRADLE_VERSION}..."
    GRADLE_ZIP="${TMP_DIR}/gradle-${GRADLE_VERSION}-bin.zip"
    GRADLE_URL="https://services.gradle.org/distributions/gradle-${GRADLE_VERSION}-bin.zip"

    if safe_wget "$GRADLE_ZIP" "$GRADLE_URL"; then
        sudo mkdir -p /opt/gradle
        if sudo unzip -qo "$GRADLE_ZIP" -d /opt/gradle; then
            sudo ln -sfn "/opt/gradle/gradle-${GRADLE_VERSION}/bin/gradle" /usr/local/bin/gradle
            sudo tee /etc/profile.d/gradle.sh >/dev/null <<EOF
export GRADLE_HOME=/opt/gradle/gradle-${GRADLE_VERSION}
export PATH=\$GRADLE_HOME/bin:\$PATH
EOF
            sudo chmod +x /etc/profile.d/gradle.sh
            hash -r
            echo "[DONE] Gradle ${GRADLE_VERSION} installed."
            STATUS_GRADLE="INSTALLED (${GRADLE_VERSION})"
        else
            echo "[FAIL] Failed to unzip Gradle archive."
            STATUS_GRADLE="FAILED"
        fi
    else
        echo "[FAIL] Failed to download Gradle ${GRADLE_VERSION}."
        STATUS_GRADLE="FAILED"
    fi
fi

# ------------------------------------------------------------------------------
# 5. Ansible (Latest available via APT)
# ------------------------------------------------------------------------------
echo ""
echo "--- [5/6] Checking Ansible ---"
if command -v ansible >/dev/null 2>&1; then
    echo "[OK] Ansible is already installed: $(ansible --version 2>&1 | head -n 1)"
    STATUS_ANSIBLE="OK (already installed)"
else
    echo "[INSTALL] Installing Ansible..."
    apt_update_once
    if sudo apt-get install -y ansible; then
        echo "[DONE] Ansible installed."
        STATUS_ANSIBLE="INSTALLED"
    else
        echo "[FAIL] Failed to install Ansible."
        STATUS_ANSIBLE="FAILED"
    fi
fi

# ------------------------------------------------------------------------------
# 6. Jenkins (Latest LTS Global via Official APT Repo)
# ------------------------------------------------------------------------------
echo ""
echo "--- [6/6] Checking Jenkins ---"

# Remove Snap Jenkins if another batch installed it (avoids port 8080 conflict)
if command -v snap >/dev/null 2>&1 && snap list jenkins >/dev/null 2>&1; then
    echo "[CLEANUP] Removing conflicting Snap Jenkins installation..."
    sudo snap remove jenkins || echo "[WARN] Could not remove Snap Jenkins."
fi

if dpkg -s jenkins >/dev/null 2>&1; then
    echo "[OK] Jenkins (APT) is already installed."
    STATUS_JENKINS="OK (already installed)"
else
    echo "[INSTALL] Setting up official Jenkins APT repository..."
    # Remove any broken/stale Jenkins repo files left by earlier batches
    sudo rm -f /etc/apt/sources.list.d/jenkins.list /usr/share/keyrings/jenkins-keyring.asc
    sudo mkdir -p /etc/apt/keyrings

    if safe_wget "${TMP_DIR}/jenkins-keyring.asc" "https://pkg.jenkins.io/debian-stable/jenkins.io-2026.key"; then
        sudo mv "${TMP_DIR}/jenkins-keyring.asc" /etc/apt/keyrings/jenkins-keyring.asc
        sudo chmod 644 /etc/apt/keyrings/jenkins-keyring.asc
        echo "deb [signed-by=/etc/apt/keyrings/jenkins-keyring.asc] https://pkg.jenkins.io/debian-stable binary/" \
            | sudo tee /etc/apt/sources.list.d/jenkins.list >/dev/null
        sudo apt-get update -y || echo "[WARN] apt-get update had warnings, attempting Jenkins install..."
        if sudo apt-get install -y jenkins; then
            echo "[DONE] Jenkins installed."
            STATUS_JENKINS="INSTALLED"
        else
            echo "[FAIL] Failed to install Jenkins via APT."
            STATUS_JENKINS="FAILED"
        fi
    else
        echo "[FAIL] Failed to download Jenkins GPG key."
        STATUS_JENKINS="FAILED"
    fi
fi

# Configure Jenkins service (Java 21 pin + passwordless sudo for Ansible deployments)
if dpkg -s jenkins >/dev/null 2>&1; then
    if [[ -x "${JAVA21_HOME}/bin/java" ]]; then
        sudo mkdir -p /etc/systemd/system/jenkins.service.d
        sudo tee /etc/systemd/system/jenkins.service.d/override.conf >/dev/null <<EOF
[Service]
Environment="JAVA_HOME=${JAVA21_HOME}"
EOF
    fi

    # Grant jenkins user passwordless sudo for Experiment 8 Ansible CD jobs
    if [[ ! -f /etc/sudoers.d/jenkins ]]; then
        echo "[CONFIG] Granting passwordless sudo to jenkins user (for Ansible CD)..."
        echo "jenkins ALL=(ALL) NOPASSWD: ALL" | sudo tee /etc/sudoers.d/jenkins >/dev/null
        sudo chmod 0440 /etc/sudoers.d/jenkins
    fi

    # Warn if a non-Jenkins process is already holding port 8080
    if command -v ss >/dev/null 2>&1; then
        PORT_CHECK="$(sudo ss -tulpn 2>/dev/null | grep ':8080 ' | grep -v java || true)"
        if [[ -n "$PORT_CHECK" ]]; then
            echo "[WARN] Another non-Java process is using port 8080:"
            echo "       $PORT_CHECK"
        fi
    fi

    sudo systemctl daemon-reload
    sudo systemctl enable jenkins >/dev/null 2>&1 || true
    if ! sudo systemctl restart jenkins; then
        echo "[WARN] Jenkins failed to start. Check: sudo journalctl -u jenkins -n 30"
        STATUS_JENKINS="INSTALLED (service error)"
    fi

    # If Jenkins was already set up by another batch (no initialAdminPassword), offer a quick reset
    if ! sudo test -f /var/lib/jenkins/secrets/initialAdminPassword; then
        echo ""
        read -r -t 15 -p "[PROMPT] Jenkins is already configured (another batch's login may exist). Reset login to admin / admin123? [y/N]: " RESET_ANS || RESET_ANS="n"
        echo ""
        if [[ "${RESET_ANS,,}" == "y" ]]; then
            echo "[CONFIG] Resetting Jenkins admin login to admin / admin123..."
            sudo mkdir -p /var/lib/jenkins/init.groovy.d
            sudo tee /var/lib/jenkins/init.groovy.d/reset-user.groovy >/dev/null <<'EOF'
import jenkins.model.*
import hudson.security.*

def instance = Jenkins.getInstance()
def hudsonRealm = new HudsonPrivateSecurityRealm(false)
hudsonRealm.createAccount("admin", "admin123")
instance.setSecurityRealm(hudsonRealm)

def strategy = new FullControlOnceLoggedInAuthorizationStrategy()
strategy.setAllowAnonymousRead(false)
instance.setAuthorizationStrategy(strategy)
instance.save()
EOF
            sudo chown -R jenkins:jenkins /var/lib/jenkins/init.groovy.d
            sudo systemctl restart jenkins
            sleep 10
            sudo rm -f /var/lib/jenkins/init.groovy.d/reset-user.groovy
            echo "[DONE] Jenkins login reset to admin / admin123 (init script cleaned up)."
        fi
    fi
fi

# ------------------------------------------------------------------------------
# 7. Final Verification & Summary
# ------------------------------------------------------------------------------
hash -r
echo ""
echo "=============================================="
echo "   Setup Summary"
echo "=============================================="
printf "%-14s : %s\n" "Prerequisites" "$STATUS_PREREQS"
printf "%-14s : %s\n" "Java 11"       "$STATUS_JAVA11"
printf "%-14s : %s\n" "Java 21"       "$STATUS_JAVA21"
printf "%-14s : %s\n" "Maven 3.9"     "$STATUS_MAVEN"
printf "%-14s : %s\n" "Gradle 8.2"    "$STATUS_GRADLE"
printf "%-14s : %s\n" "Ansible"       "$STATUS_ANSIBLE"
printf "%-14s : %s\n" "Jenkins"       "$STATUS_JENKINS"
echo "----------------------------------------------"
echo "Active Versions:"
echo -n "  Java    : "; java -version 2>&1 | head -n 1 || echo "not found"
echo -n "  Maven   : "; mvn -version 2>&1 | head -n 1 || echo "not found"
echo -n "  Gradle  : "; (gradle -v 2>&1 | grep '^Gradle ') || echo "not found"
echo -n "  Ansible : "; ansible --version 2>&1 | head -n 1 || echo "not found"
echo -n "  Jenkins : "; sudo systemctl is-active jenkins 2>/dev/null || echo "not running"
echo "=============================================="
if sudo test -f /var/lib/jenkins/secrets/initialAdminPassword; then
    echo "Jenkins Initial Admin Password:"
    sudo cat /var/lib/jenkins/secrets/initialAdminPassword
fi
echo "Access Jenkins at: http://localhost:8080"
echo "Tip: Run 'hash -r' in your current terminal if mvn/gradle still points to an old path."
