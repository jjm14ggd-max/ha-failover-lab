# RDS PostgreSQL: Multi-AZ primary + cross-AZ read replica, minimum viable IaC.
#
# Why so short: the point is to reproduce a failover-capable pair and then
# *measure* it, not to model a production landing zone (no VPC, no IAM, no
# monitoring, no Secrets rotation). Bring your own subnet group SGs.
#
#   aws rds failover-db-instance --db-instance-identifier lab-pg-primary
#   aws rds promote-read-replica --db-instance-identifier lab-pg-replica
#
# The Multi-AZ standby is NOT addressable; it is a block-level replica owned by
# RDS. The read replica below is the addressable one (own endpoint, own DNS).

terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.region
}

locals {
  name = "lab-pg"
}

resource "aws_db_subnet_group" "this" {
  name       = "${local.name}-subnets"
  subnet_ids = var.subnet_ids
}

resource "aws_db_parameter_group" "pg16" {
  name   = "${local.name}-pg16"
  family = "postgres16"

  parameter {
    name  = "log_min_duration_statement"
    value = "500"
  }
}

# Primary. multi_az = true => RDS keeps a synchronously mirrored standby in the
# second AZ of the subnet group and switches the endpoint DNS on failover.
resource "aws_db_instance" "primary" {
  identifier                  = "${local.name}-primary"
  engine                      = "postgres"
  engine_version              = var.engine_version
  instance_class              = var.instance_class
  allocated_storage           = 20
  storage_type                = "gp3"
  db_name                     = "lab"
  username                    = var.db_username
  manage_master_user_password = true
  multi_az                    = true
  db_subnet_group_name        = aws_db_subnet_group.this.name
  parameter_group_name        = aws_db_parameter_group.pg16.name
  vpc_security_group_ids      = var.security_group_ids
  backup_retention_period     = 1
  apply_immediately           = true
  skip_final_snapshot         = true
}

# Read replica: asynchronous, separate endpoint, promotable by hand. This is the
# piece that mirrors the pg_basebackup standby from the local lab.
resource "aws_db_instance" "replica" {
  identifier           = "${local.name}-replica"
  replicate_source_db  = aws_db_instance.primary.identifier
  instance_class       = var.instance_class
  availability_zone    = var.replica_az != "" ? var.replica_az : null
  parameter_group_name = aws_db_parameter_group.pg16.name
  apply_immediately    = true
  skip_final_snapshot  = true
}
