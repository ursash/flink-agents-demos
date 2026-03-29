#!/bin/bash
################################################################################
#  Licensed to the Apache Software Foundation (ASF) under one
#  or more contributor license agreements.  See the NOTICE file
#  distributed with this work for additional information
#  regarding copyright ownership.  The ASF licenses this file
#  to you under the Apache License, Version 2.0 (the
#  "License"); you may not use this file except in compliance
#  with the License.  You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
#  Unless required by applicable law or agreed to in writing, software
#  distributed under the License is distributed on an "AS IS" BASIS,
#  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#  See the License for the specific language governing permissions and
# limitations under the License.
################################################################################
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$(dirname "$SCRIPT_DIR")"
PROJECT_DIR="$(dirname "$BIN_DIR")"

# Number of TaskManagers to start
NUM_TASK_MANAGERS=2

echo "====================================================="
echo "  Starting Flink Standalone Cluster With Flink-Agents"
echo "====================================================="
echo "  Number of TaskManagers: $NUM_TASK_MANAGERS"
echo "====================================================="

cd "$PROJECT_DIR"

if [ -f "$PROJECT_DIR/.env" ]; then
    set -a
    source "$PROJECT_DIR/.env"
    set +a
fi

resolve_python_bin() {
    if ! command -v uv >/dev/null 2>&1; then
        echo "Error: uv is required but was not found in PATH." >&2
        exit 1
    fi

    if [ -n "${FLINK_DEMO_PYTHON_BIN:-}" ]; then
        if [ ! -x "$FLINK_DEMO_PYTHON_BIN" ]; then
            echo "Error: FLINK_DEMO_PYTHON_BIN is set but not executable: $FLINK_DEMO_PYTHON_BIN" >&2
            exit 1
        fi
        echo "$FLINK_DEMO_PYTHON_BIN"
        return
    fi

    for version in 3.11 3.10; do
        uv_python=$(uv python find "$version" 2>/dev/null || true)
        if [ -n "$uv_python" ] && [ -x "$uv_python" ]; then
            echo "$uv_python"
            return
        fi
    done

    echo "Python 3.11 not found via uv. Installing it..."
    uv python install 3.11
    uv_python=$(uv python find 3.11 2>/dev/null || true)
    if [ -n "$uv_python" ] && [ -x "$uv_python" ]; then
        echo "$uv_python"
        return
    fi

    echo "Error: Failed to provision Python 3.10/3.11 via uv." >&2
    exit 1
}

resolve_java_home() {
    if [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/java" ]; then
        echo "$JAVA_HOME"
        return
    fi

    if ! command -v java >/dev/null 2>&1; then
        echo "Error: java was not found in PATH and JAVA_HOME is not set." >&2
        exit 1
    fi

    local java_bin
    java_bin="$(command -v java)"

    if command -v readlink >/dev/null 2>&1; then
        java_bin="$(readlink -f "$java_bin" 2>/dev/null || echo "$java_bin")"
    fi

    local detected_java_home
    detected_java_home="$(dirname "$(dirname "$java_bin")")"

    if [ ! -x "$detected_java_home/bin/java" ]; then
        echo "Error: Failed to resolve JAVA_HOME from java executable: $java_bin" >&2
        exit 1
    fi

    echo "$detected_java_home"
}

PYTHON_BIN="$(resolve_python_bin)"
PYTHON_VERSION="$("$PYTHON_BIN" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"

if [ "$PYTHON_VERSION" != "3.10" ] && [ "$PYTHON_VERSION" != "3.11" ]; then
    echo "Error: Resolved Python is $PYTHON_VERSION, but this demo requires Python 3.10 or 3.11." >&2
    exit 1
fi

echo "Using Python interpreter: $PYTHON_BIN ($PYTHON_VERSION)"

export JAVA_HOME="$(resolve_java_home)"
echo "Using JAVA_HOME: $JAVA_HOME"

if [ ! -d "flink-1.20.3" ]; then
    # Download Flink 1.20.3 (skip if already exists)
    if [ ! -f "flink-1.20.3-bin-scala_2.12.tgz" ]; then
        curl -LO https://archive.apache.org/dist/flink/flink-1.20.3/flink-1.20.3-bin-scala_2.12.tgz
    else
        echo "flink-1.20.3-bin-scala_2.12.tgz already exists, skipping download"
    fi

    # Extract the archive
    tar -xzf flink-1.20.3-bin-scala_2.12.tgz
else
    echo "flink-1.20.3 already exists, skipping setup"
fi

# Set FLINK_HOME environment variable
export FLINK_HOME=$(pwd)/flink-1.20.3

# Copy the flink-python JAR from opt to lib (required for PyFlink)
cp $FLINK_HOME/opt/flink-python-1.20.3.jar $FLINK_HOME/lib/

# Copy custom Flink config to Flink conf directory as config.yaml
cp $SCRIPT_DIR/flink_config.yaml $FLINK_HOME/conf/config.yaml

# Automatically set agent.baseLogDir to FLINK_HOME/log
sed -i '' "s|baseLogDir: EVENT_LOG_DIR_PLACEHOLDER|baseLogDir: $FLINK_HOME/log|" $FLINK_HOME/conf/config.yaml

# Download Kafka connector (skip if already exists)
if [ ! -f "$FLINK_HOME/lib/flink-sql-connector-kafka-3.4.0-1.20.jar" ]; then
    curl -L -o $FLINK_HOME/lib/flink-sql-connector-kafka-3.4.0-1.20.jar https://repo1.maven.org/maven2/org/apache/flink/flink-sql-connector-kafka/3.4.0-1.20/flink-sql-connector-kafka-3.4.0-1.20.jar
else
    echo "flink-sql-connector-kafka-3.4.0-1.20.jar already exists, skipping download"
fi

if [ -d "venv" ]; then
    if [ ! -x "venv/bin/python" ]; then
        echo "Existing venv is incomplete. Recreating it..."
        rm -rf venv
    else
        VENV_PYTHON_VERSION="$(venv/bin/python -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
        if [ "$VENV_PYTHON_VERSION" != "$PYTHON_VERSION" ]; then
            echo "Existing venv uses Python $VENV_PYTHON_VERSION, expected $PYTHON_VERSION. Recreating it..."
            rm -rf venv
        fi
    fi
fi

if [ ! -d "venv" ]; then
    uv venv venv --python "$PYTHON_BIN"
fi

source venv/bin/activate

python --version

# Download flink-agents wheel (skip if already exists)
if [ ! -f "flink_agents-0.2.0-py3-none-any.whl" ]; then
    curl -LO https://archive.apache.org/dist/flink/flink-agents-0.2.0/python/flink_agents-0.2.0-py3-none-any.whl
else
    echo "flink_agents-0.2.0-py3-none-any.whl already exists, skipping download"
fi

uv pip install --python venv/bin/python \
    flink_agents-0.2.0-py3-none-any.whl \
    "apache-flink==1.20.3" \
    "elasticsearch~=8.19" \
    "setuptools>=75.3,<82"

# Set PYTHONPATH to your Python site-packages directory
export PYTHONPATH=$(venv/bin/python -c 'import sysconfig; print(sysconfig.get_paths()["purelib"])')

# Copy the JAR from the Python package to Flink's lib directory
cp $PYTHONPATH/flink_agents/lib/flink-1.20/flink-agents-dist-*.jar $FLINK_HOME/lib/

# Set environment variable for metric history directory and job metadata directory
export METRIC_HISTORY_DIR="$PROJECT_DIR/tmp/metric_history"
export JOB_METADATA_DIR="$PROJECT_DIR/tmp/job_metadata"

# Start JobManager
echo "Starting JobManager..."
$FLINK_HOME/bin/jobmanager.sh start

# Start TaskManagers
echo "Starting $NUM_TASK_MANAGERS TaskManager(s)..."
for i in $(seq 1 $NUM_TASK_MANAGERS); do
    echo "  Starting TaskManager $i..."
    $FLINK_HOME/bin/taskmanager.sh start
done

echo "Flink cluster started successfully!"
echo "  Web UI: http://localhost:8082"

# Start watermark collector in background
echo "Starting watermark collector..."
"$SCRIPT_DIR/start_metric_collector.sh" --background