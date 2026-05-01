# Architecture — Deployment Notes

**Author:** Rodrigo Pinto Aguilera

---

## 1. Introduction

This document covers the full AWS deployment of the **game-store** REST service — a Python/Flask application backed by a PostgreSQL database. The goal was to build a functional, secure, scalable, and decoupled cloud architecture following AWS best practices.

Key services used: EC2, RDS, S3, ALB, Auto Scaling, VPC, CloudWatch, SNS.

---

## 2. General Architecture

The deployment runs in `us-east-1`. The VPC segments resources across public subnets (load balancer) and private subnets (EC2 instances and RDS), with an Internet Gateway providing outbound/inbound internet access only through the public layer.

Internet traffic enters exclusively via the Application Load Balancer, which distributes requests across EC2 instances running Gunicorn. The instances connect to an RDS PostgreSQL instance in a separate private DB subnet group. Swagger UI is hosted statically on S3.

---

## 3. Network Infrastructure

### 3.1 VPC

A VPC named `practica-vpc` was created in `us-east-1` with CIDR `10.0.0.0/16`.

### 3.2 Subnets

The network is split across three tiers:

**Public subnets** (`public-subnet-a`, `public-subnet-b`): one per AZ, host the ALB only.

**Private application subnets** (`private-subnet-a`, `private-subnet-b`): manually created, host EC2 instances. No direct internet access.

**Private DB subnets** (`RDS-Pvtsubnet-1`, `RDS-Pvtsubnet-5`): automatically created by AWS when configuring the RDS subnet group. Dedicated to the database tier.

### 3.3 Internet Gateway

An Internet Gateway (IGW) is attached to the VPC. Only the public route table references it.

### 3.4 Route Tables

| Table | Subnets | Routes |
|---|---|---|
| `public-route-table` | public-subnet-a/b | `0.0.0.0/0` → IGW + local |
| `private-route-table` | private-subnet-a/b | local only |
| `RDS-Pvt-rt` | RDS-Pvtsubnet-1/5 | local only |

---

## 4. EC2 Instance

An initial EC2 instance (Amazon Linux 2) was launched to validate the application stack. Steps taken:

1. Opened a temporary security group allowing SSH (22) and custom TCP (8000).
2. SSH'd into the instance and installed Python, pip, and Gunicorn.
3. Uploaded the game-store service files.
4. Verified the service manually: `python3 -m gunicorn --bind 0.0.0.0:8000 initAlchemy:api --daemon`.
5. Confirmed a `200 OK` from `http://<public-ip>:8000/api/game`.

After validation, an **AMI** was created from this instance for use in the Launch Template.

---

## 5. Database (Amazon RDS)

### 5.1 Instance configuration

| Setting | Value |
|---|---|
| Engine | PostgreSQL 15 |
| Instance name | `practica` |
| Port | 5432 |
| Subnet group | RDS private subnets |
| Public accessibility | No |

### 5.2 Security group

A `SG-RDS` security group was created allowing inbound PostgreSQL (5432) traffic only from `SG-EC2`. No other source is permitted.

### 5.3 Initialisation

The `init-db.sql` script was run against the instance to create:
- Database: `practica`
- User: `aws`
- Password: `flaskroot`

### 5.4 Connection endpoint

```
practica.c8rtebavtwzb.us-east-1.rds.amazonaws.com
```

Full connection string:
```
postgresql://aws:flaskroot@practica.c8rtebavtwzb.us-east-1.rds.amazonaws.com:5432/practica
```

---

## 6. Service Preparation (AMI + Launch Template)

### 6.1 AMI

Once the EC2 instance was verified, an AMI was captured to snapshot the exact system state (Python env, installed packages, app files).

### 6.2 Launch Template

The Launch Template uses the AMI and includes this User Data script:

```bash
#!/bin/bash
su - ec2-user << EOF
cd ~/game-store
export DATABASE_URI=postgresql://aws:flaskroot@practica.c8rtebavtwzb.us-east-1.rds.amazonaws.com:5432/practica
python3 -m gunicorn --bind 0.0.0.0:8000 initAlchemy:api --daemon
EOF
```

This ensures every new instance launched by the ASG automatically connects to RDS and starts serving requests.

### 6.3 Auto Scaling Group

| Setting | Value |
|---|---|
| Subnets | private-subnet-a, private-subnet-b |
| Min capacity | 2 |
| Desired capacity | 2 |
| Max capacity | 4 |
| Scaling policy | Target Tracking — CPU 60% |
| Warm-up | 120 seconds |

### 6.4 Application Load Balancer

| Setting | Value |
|---|---|
| Scheme | Internet-facing |
| Subnets | public-subnet-a, public-subnet-b |
| Listener | HTTP port 80 |
| Default action | Forward to target group |
| DNS name | `game-store-lb-EC2-948375207.us-east-1.elb.amazonaws.com` |

### 6.5 Target Group

- Protocol: HTTP
- Port: 8000
- Health check: `GET /api/user`
- Both instances registered as **Healthy**

### 6.6 Fault tolerance scenarios

| Scenario | System response |
|---|---|
| EC2 instance failure | ASG replaces it; ALB stops routing via health checks |
| AZ partial outage | ASG shifts capacity to remaining AZ |
| Traffic spike | ASG scales out to 3–4 instances |
| Degraded instance | Health check failure triggers ASG replacement |

---

## 7. Security

Security Groups are chained to enforce least-privilege access:

```
Internet → SG-ALB (80) → SG-EC2 (8000) → SG-RDS (5432)
```

No layer accepts traffic from an unexpected source.

---

## 8. Amazon S3

A single S3 bucket hosts the Swagger UI:

| Setting | Value |
|---|---|
| Bucket | `practica-game_store-swagger-2` |
| Region | `us-east-1` |
| Static website | Enabled |
| Index document | `index.html` |
| Public URL | `http://practica-game-store-swagger-2.s3-website-us-east-1.amazonaws.com/` |

The `swagger-config.yaml` was updated with the ALB DNS before upload so that "Try it out" calls route to the live service.

---

## 9. Monitoring

### 9.1 CloudWatch

Three areas are monitored:

**RDS health:** CPU at 3–4%, free storage stable, DB connections correlated with API test runs.

**ALB/EC2 availability:** `UnHealthyHostCount` held at 0 throughout. EC2 CPU utilisation nominal.

### 9.2 SNS alerting

Topic `alarm-topic` with email subscription. Alarms fire on:

| Alarm | Condition |
|---|---|
| `ASG-HighCPU` | CPU > 80% for 5 min |
| `RDS-HighCPU` | CPU > 80% for 1 min |
| `RDS-HighConnections` | Connections > 80 for 1 min |
| `RDS-Storage` | Free storage < 20 GB for 1 min |
| `ALB-UnHealthy-A/B` | UnHealthyHostCount > 0 for 1 datapoint |

A test was performed by simulating a failure in AZ-b. The `ALB-UnHealthy-B` alarm fired and an SNS email was received within seconds.

---

## 10. Conclusions

The deployment successfully demonstrates a production-ready, multi-AZ AWS architecture with:

- Static content served from S3
- REST API running on EC2 behind a load balancer
- Managed database decoupled from the application tier
- Auto Scaling ensuring availability under load variations
- Security via layered, least-privilege Security Groups
- Observability through CloudWatch dashboards and SNS email alerts

Key takeaways: public/private subnet separation is essential for security; managed services like RDS and ALB significantly reduce operational overhead; Auto Scaling with Target Tracking is straightforward to configure and highly effective.
