# game-store — REST API Deployment on AWS

A production-grade deployment of the **game-store** REST service on Amazon Web Services, featuring high availability, auto-scaling, managed database, monitoring, and a VPC-isolated network architecture.

**Author:** Rodrigo Pinto Aguilera

---

## Table of Contents

- [Architecture Overview](#architecture-overview)
- [AWS Services Used](#aws-services-used)
- [Network & VPC](#network--vpc)
- [EC2 & Application Service](#ec2--application-service)
- [Database (Amazon RDS)](#database-amazon-rds)
- [Storage (Amazon S3)](#storage-amazon-s3)
- [High Availability & Auto Scaling](#high-availability--auto-scaling)
- [Security](#security)
- [Monitoring & Alerting](#monitoring--alerting)
- [Local Setup](#local-setup)
- [Project Structure](#project-structure)

---

## Architecture Overview

The system is deployed in the `us-east-1` (N. Virginia) region. All components are enclosed within a custom VPC and segmented across public and private subnets spanning two Availability Zones.

```
Internet
    │
    ▼
[Application Load Balancer]  ← public subnets (AZ-a, AZ-b)
    │
    ▼
[Auto Scaling Group]
  ├── EC2 (REST Service) ← private subnet AZ-a
  └── EC2 (REST Service) ← private subnet AZ-b
    │
    ▼
[Amazon RDS – PostgreSQL 15] ← private DB subnets
    
[Amazon S3]  ← Swagger UI (static website hosting)
[CloudWatch + SNS]  ← Monitoring & email alerts
```

---

## AWS Services Used

| Service | Role |
|---|---|
| **EC2** | Hosts the Python/Flask REST service via Gunicorn |
| **RDS (PostgreSQL 15)** | Managed relational database, isolated in private subnets |
| **S3** | Static hosting for Swagger UI |
| **ELB (ALB)** | Internet-facing load balancer, single entry point |
| **Auto Scaling** | Dynamic scaling based on CPU utilisation |
| **VPC** | Isolated virtual network with public/private segmentation |
| **CloudWatch** | Infrastructure metrics and dashboards |
| **SNS** | Email alerting when alarms are triggered |

---

## Network & VPC

### VPC Configuration

| Property | Value |
|---|---|
| Name | `practica-vpc` |
| CIDR | `10.0.0.0/16` |
| Region | `us-east-1` |

### Subnets

| Name | Type | AZ | Purpose |
|---|---|---|---|
| `public-subnet-a` | Public | us-east-1a | ALB |
| `public-subnet-b` | Public | us-east-1b | ALB |
| `private-subnet-a` | Private | us-east-1a | EC2 instances |
| `private-subnet-b` | Private | us-east-1b | EC2 instances |
| `RDS-Pvtsubnet-1` | Private | us-east-1a | RDS (auto-created) |
| `RDS-Pvtsubnet-5` | Private | us-east-1b | RDS (auto-created) |

### Route Tables

| Table | Associated subnets | Default route |
|---|---|---|
| `public-route-table` | public-subnet-a/b | `0.0.0.0/0` → Internet Gateway |
| `private-route-table` | private-subnet-a/b | local only |
| `RDS-Pvt-rt` | RDS-Pvtsubnet-1/5 | local only |

An **Internet Gateway** is attached to the VPC and referenced only by the public route table, ensuring EC2 instances and RDS are never directly reachable from the internet.

---

## EC2 & Application Service

### Instance Configuration

- **OS:** Amazon Linux 2
- **Runtime:** Python 3, pip, Gunicorn
- **Port:** `8000`
- **Service start command:**

```bash
python3 -m gunicorn --bind 0.0.0.0:8000 initAlchemy:api --daemon
```

### AMI & Launch Template

After validating the initial EC2 instance, an **Amazon Machine Image (AMI)** was created from it to capture the full environment state. A **Launch Template** was then defined using that AMI with the following `User Data` script to auto-start the service on every new instance:

```bash
#!/bin/bash
su - ec2-user << EOF
cd ~/game-store
export DATABASE_URI=postgresql://aws:flaskroot@<rds-endpoint>:5432/practica
python3 -m gunicorn --bind 0.0.0.0:8000 initAlchemy:api --daemon
EOF
```

---

## Database (Amazon RDS)

| Property | Value |
|---|---|
| Engine | PostgreSQL 15 |
| Instance identifier | `practica` |
| Port | `5432` |
| Subnet group | DB private subnets |
| Multi-AZ | Yes (via subnet group) |
| Public access | No |

### Connection string format

```
postgresql://aws:flaskroot@<rds-endpoint>:5432/practica
```

The `DATABASE_URI` environment variable is injected at instance launch via the Launch Template User Data. See [`database/init-db.sql`](database/init-db.sql) for schema initialisation.

---

## Storage (Amazon S3)

| Property | Value |
|---|---|
| Bucket name | `practica-game_store-swagger-2` |
| Region | `us-east-1` |
| Purpose | Swagger UI static website |
| Static website hosting | Enabled (`index.html`) |

### Bucket policy (public read)

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "PublicReadGetObject",
      "Effect": "Allow",
      "Principal": "*",
      "Action": "s3:GetObject",
      "Resource": "arn:aws:s3:::practica-game-store-swagger-2/*"
    }
  ]
}
```

The `swagger-config.yaml` file was edited before upload to point the ALB DNS as the API server URL, enabling live "Try it out" calls from the Swagger UI.

---

## High Availability & Auto Scaling

### Application Load Balancer

| Property | Value |
|---|---|
| Type | Internet-facing ALB |
| Listener | HTTP port 80 |
| Placement | Public subnets (AZ-a, AZ-b) |
| DNS | `game-store-lb-EC2-948375207.us-east-1.elb.amazonaws.com` |

### Target Group

- Protocol: HTTP, Port `8000`
- Health check path: `/api/user`
- Instances must pass health checks before receiving traffic

### Auto Scaling Group

| Property | Value |
|---|---|
| Min capacity | 2 |
| Max capacity | 4 |
| Subnets | private-subnet-a, private-subnet-b |
| Scaling policy | Target Tracking – CPU at 60% |
| Warm-up period | 120 seconds |

### Fault Tolerance

| Failure scenario | Response |
|---|---|
| EC2 instance crash | ASG detects and replaces; ALB stops routing to failed instance |
| AZ outage | ASG launches instances in the remaining AZ |
| Traffic spike | ASG scales up to 3–4 instances automatically |
| Unhealthy instance | Health check failure triggers replacement |

---

## Security

Security follows the **principle of least privilege** through Security Group chaining:

| Security Group | Inbound rule | Purpose |
|---|---|---|
| `SG-ALB` | Port 80 from `0.0.0.0/0` | Only public-facing component |
| `SG-EC2` | Port 8000 from `SG-ALB` only | EC2 unreachable directly from internet |
| `SG-RDS` | Port 5432 from `SG-EC2` only | Database reachable only from application layer |

---

## Monitoring & Alerting

### CloudWatch Metrics Monitored

- **RDS:** `CPUUtilization`, `FreeStorageSpace`, `DatabaseConnections`
- **EC2/ASG:** `CPUUtilization`
- **ALB:** `UnHealthyHostCount`

### SNS Alarms

An SNS topic (`alarm-topic`) sends email alerts when any threshold is breached:

| Alarm | Metric | Threshold |
|---|---|---|
| `ASG-HighCPU` | EC2 CPU | > 80% |
| `RDS-HighCPU` | RDS CPU | > 80% |
| `RDS-HighConnections` | DB connections | > 80 |
| `RDS-Storage` | Free storage | < 2 GB |
| `ALB-UnHealthy-A` | Unhealthy hosts AZ-a | > 0 |
| `ALB-UnHealthy-B` | Unhealthy hosts AZ-b | > 0 |

---

## Local Setup

### Prerequisites

- Python 3.8+
- PostgreSQL 15
- pip

### Steps

```bash
# 1. Clone the repository
git clone https://github.com/rodrigopintoaguilera/game-store-aws.git
cd game-store-aws

# 2. Install dependencies
cd game-store
pip install -r requirements.txt

# 3. Initialise the database
psql -U postgres -f database/init-db.sql

# 4. Set the connection string
export DATABASE_URI=postgresql://aws:flaskroot@localhost/practica

# 5. Run the development server
python3 initAlchemy.py

# Or with Gunicorn (production-like)
python3 -m gunicorn --bind 0.0.0.0:8000 initAlchemy:api
```

The API will be available at `http://localhost:8000/api`.

For the Swagger UI, open `swagger/index.html` in a browser after setting the server URL in `swagger/swagger-config.yaml`.

---

## Project Structure

```
.
├── README.md
├── game-store/              # Python/Flask REST service
│   ├── initAlchemy.py       # Application entry point
│   └── requirements.txt     # Python dependencies
├── swagger/                 # Swagger UI (deploy to S3)
│   ├── index.html
│   ├── swagger-config.yaml  # API spec – update server URL before upload
│   └── ...
├── database/
│   └── init-db.sql          # PostgreSQL schema + user setup
├── infra/
│   ├── user-data.sh         # EC2 Launch Template user data script
│   └── s3-bucket-policy.json
└── docs/
    └── architecture.md      # Detailed deployment notes
```

---

## License

MIT — see [LICENSE](LICENSE)
