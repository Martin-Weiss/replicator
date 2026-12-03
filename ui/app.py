import os
import subprocess
from functools import wraps
from flask import Flask, request, Response, render_template, jsonify

app = Flask(__name__)

AUTH_USER = os.environ.get("AUTH_USER", "admin")
AUTH_PASS = os.environ.get("AUTH_PASS", "admin")
DATA_DIR = os.environ.get("DATA_DIR", "/app")
EXEC_DIR = os.environ.get("EXEC_DIR", "/app")

running_jobs = {}

def check_auth(username, password):
    return username == AUTH_USER and password == AUTH_PASS

def authenticate():
    return Response(
        'Authentication required.', 401,
        {'WWW-Authenticate': 'Basic realm="Login Required"'}
    )

def requires_auth(f):
    @wraps(f)
    def decorated(*args, **kwargs):
        auth = request.authorization
        if not auth or not check_auth(auth.username, auth.password):
            return authenticate()
        return f(*args, **kwargs)
    return decorated

@app.route('/')
@requires_auth
def index():
    return render_template('index.html')

@app.route('/api/config', methods=['GET'])
@requires_auth
def get_config():
    config_path = os.path.join(DATA_DIR, 'config.yaml')
    if os.path.exists(config_path):
        with open(config_path, 'r') as f:
            return jsonify({"config": f.read()})
    return jsonify({"config": ""})

@app.route('/api/config', methods=['POST'])
@requires_auth
def save_config():
    config_path = os.path.join(DATA_DIR, 'config.yaml')
    data = request.json.get('config', '')
    with open(config_path, 'w') as f:
        f.write(data)
    return jsonify({"status": "success"})

@app.route('/api/charts', methods=['GET'])
@requires_auth
def get_charts():
    charts_path = os.path.join(DATA_DIR, 'charts.yaml')
    if os.path.exists(charts_path):
        with open(charts_path, 'r') as f:
            return jsonify({"charts": f.read()})
    return jsonify({"charts": ""})

@app.route('/api/charts', methods=['POST'])
@requires_auth
def save_charts():
    charts_path = os.path.join(DATA_DIR, 'charts.yaml')
    data = request.json.get('charts', '')
    with open(charts_path, 'w') as f:
        f.write(data)
    return jsonify({"status": "success"})

@app.route('/api/status', methods=['GET'])
@requires_auth
def get_status():
    for job in list(running_jobs.keys()):
        if running_jobs[job].poll() is not None:
            del running_jobs[job]
    return jsonify({job: "running" for job in running_jobs.keys()})

@app.route('/api/run/<job>', methods=['POST'])
@requires_auth
def run_job(job):
    scripts = {
        "fetch": "fetch-image.txt.sh",
        "helm": "replicate-helm.sh",
        "replicate": "replicator.sh",
        "stage": "staging.sh"
    }
    if job not in scripts:
        return jsonify({"error": "Invalid job"}), 400

    script_name = scripts[job]
    script_path = os.path.join(EXEC_DIR, script_name)
    config_path = os.path.join(DATA_DIR, "config.yaml")

    cmd = ["bash", script_path]
    if job in ["helm", "replicate", "stage"]:
        cmd.extend(["-c", config_path])

    if job == "stage":
        stage_name = request.json.get("stage")
        if not stage_name:
            return jsonify({"error": "Stage name required"}), 400
        cmd.append(stage_name)

    if job == "helm":
        charts_path = os.path.join(DATA_DIR, "charts.yaml")
        cmd.extend(["-f", charts_path, "-i", os.path.join(DATA_DIR, "images")])

    # Inject paths to ensure helm and regctl are found
    run_env = os.environ.copy()
    run_env["PATH"] = f"/usr/local/bin:/app:{run_env.get('PATH', '')}"

    if job in running_jobs and running_jobs[job].poll() is None:
        return jsonify({"error": "Job already running"}), 400

    p = subprocess.Popen(cmd, cwd=DATA_DIR, env=run_env)
    running_jobs[job] = p
    return jsonify({"status": "started", "job": job})

@app.route('/api/logs/<log_name>', methods=['GET'])
@requires_auth
def get_logs(log_name):
    if ".." in log_name or "/" in log_name:
        return jsonify({"error": "Invalid log name"}), 400

    if log_name == "all":
        all_lines = []
        log_files = ["fetch_run.log", "replicator_run.log", "helm_replicator.log", "staging_run.log"]
        for fname in log_files:
            log_path = os.path.join(DATA_DIR, fname)
            if os.path.exists(log_path):
                job_name = fname.split('_')[0]
                with open(log_path, 'r') as f:
                    current_ts = "[1970-01-01 00:00:00]"
                    for line in f:
                        if len(line) > 21 and line.startswith('[20'):
                            current_ts = line[:21]
                            content = line[22:]
                            all_lines.append((current_ts, job_name, content))
                        else:
                            all_lines.append((current_ts, job_name, line))
        
        all_lines.sort(key=lambda x: x[0])
        log_content = "".join([f"{ts} [{job}] {content}" for ts, job, content in all_lines])
        return jsonify({"log": log_content or "No logs generated yet."})

    log_path = os.path.join(DATA_DIR, log_name)
    if os.path.exists(log_path):
        with open(log_path, 'r') as f:
            return jsonify({"log": f.read()})
    return jsonify({"log": "Log file not found or has not been generated yet."})

@app.route('/api/logs/<log_name>', methods=['DELETE'])
@requires_auth
def delete_log(log_name):
    if ".." in log_name or "/" in log_name:
        return jsonify({"error": "Invalid log name"}), 400

    if log_name == "all":
        log_files = ["fetch_run.log", "replicator_run.log", "helm_replicator.log", "staging_run.log", 
                     "replicator_success.log", "replicator_failed.log", "staging_success.log", "staging_failed.log"]
        deleted = False
        for fname in log_files:
            log_path = os.path.join(DATA_DIR, fname)
            if os.path.exists(log_path):
                try:
                    os.remove(log_path)
                    deleted = True
                except:
                    pass
        if deleted:
            return jsonify({"status": "success", "message": "All logs deleted."})
        return jsonify({"error": "No log files found."}), 404

    log_path = os.path.join(DATA_DIR, log_name)
    if os.path.exists(log_path):
        try:
            os.remove(log_path)
            return jsonify({"status": "success", "message": f"Log {log_name} deleted."})
        except Exception as e:
            return jsonify({"error": str(e)}), 500
    return jsonify({"error": "Log file not found."}), 404

if __name__ == '__main__':
    app.run(host='0.0.0.0', port=5000)