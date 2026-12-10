variable "region" {
  description = "AWS region for both instances."
  type        = string
  default     = "ap-northeast-2"
}

variable "subnet_ids" {
  description = "At least two subnets in different AZs (RDS Multi-AZ requirement)."
  type        = list(string)
}

variable "security_group_ids" {
  description = "SGs that already allow 5432 from your client / app tier."
  type        = list(string)
}

variable "instance_class" {
  description = "db.t4g.micro is enough for a lab; Multi-AZ doubles the cost."
  type        = string
  default     = "db.t4g.micro"
}

variable "engine_version" {
  description = "Major version only: RDS picks the current minor, which moves."
  type        = string
  default     = "16"
}

variable "db_username" {
  description = "Master user. The password is created and kept by Secrets Manager."
  type        = string
  default     = "labdba"
}

variable "replica_az" {
  description = "AZ for the read replica; leave empty to let RDS choose."
  type        = string
  default     = ""
}
