#!/bin/bash
# EC2 Launch Template – User Data Script
# Injects the DATABASE_URI and starts the game-store REST service via Gunicorn.
# Replace <RDS_ENDPOINT> with your actual RDS DNS endpoint before use.

su - ec2-user << EOF
cd ~/game-store
export DATABASE_URI=postgresql://aws:flaskroot@<RDS_ENDPOINT>:5432/practica
python3 -m gunicorn --bind 0.0.0.0:8000 initAlchemy:api --daemon
EOF
