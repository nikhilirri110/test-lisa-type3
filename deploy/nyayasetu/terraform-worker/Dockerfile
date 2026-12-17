FROM hashicorp/terraform:1.9.8 AS terraform

FROM node:22-bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates \
    && update-ca-certificates \
    && rm -rf /var/lib/apt/lists/*
ENV NODE_ENV=production \
    HOME=/tmp \
    TYPE3_TERRAFORM_ROOT=/opt/nyayasetu/terraform \
    TYPE3_WORK_ROOT=/tmp/type3-worker

COPY --from=terraform /bin/terraform /usr/local/bin/terraform
WORKDIR /srv/terraform-worker
COPY deploy/nyayasetu/terraform-worker/*.mjs ./
COPY deploy/nyayasetu/type3-firm.mjs ./type3-firm.mjs
COPY deploy/nyayasetu/terraform/main.tf \
     deploy/nyayasetu/terraform/variables.tf \
     deploy/nyayasetu/terraform/outputs.tf \
     deploy/nyayasetu/terraform/versions.tf \
     deploy/nyayasetu/terraform/.terraform.lock.hcl \
     /opt/nyayasetu/terraform/
COPY deploy/nyayasetu/terraform/scripts/startup.sh.tftpl /opt/nyayasetu/terraform/scripts/startup.sh.tftpl

RUN mkdir -p /opt/nyayasetu/terraform/scripts /tmp/type3-worker \
    && chown -R 10001:10001 /srv/terraform-worker /opt/nyayasetu/terraform /tmp/type3-worker
USER 10001:10001
EXPOSE 8798
CMD ["node", "server.mjs"]
