output "primary_endpoint" {
  description = "Writer endpoint. Multi-AZ failover moves this DNS name to the other AZ."
  value       = aws_db_instance.primary.address
}

output "primary_resource_id" {
  value = aws_db_instance.primary.resource_id
}

output "replica_endpoint" {
  description = "Read replica endpoint — a separate DNS name, not switched on failover."
  value       = aws_db_instance.replica.address
}

output "replica_resource_id" {
  value = aws_db_instance.replica.resource_id
}

output "port" {
  value = aws_db_instance.primary.port
}

output "promote_hint" {
  description = "Read replicas do not fail over by themselves; promote is a manual step."
  value       = "aws rds promote-read-replica --db-instance-identifier ${aws_db_instance.replica.identifier}"
}
