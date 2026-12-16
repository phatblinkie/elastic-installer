TAG="9.5.6"

echo "Brian_Bowen / 1-4"

    # Prompt for registry credentials securely
    echo "===================================================="
    echo " Secure Login to registry1.dso.mil"
    echo "===================================================="
    read -r -p "Username: " REGISTRY_USERNAME
    read -r -s -p "Password: " REGISTRY_PASSWORD
    echo ""
    echo "INFO: Attempting login..."

    # Perform login securely using password-stdin
    if printf "%s\n" "$REGISTRY_PASSWORD" | podman login --username "$REGISTRY_USERNAME" --password-stdin registry1.dso.mil; then
        echo "SUCCESS: Logged into registry1.dso.mil"
    else
        echo "ERROR: Failed to log into registry1.dso.mil" >&2
        unset REGISTRY_USERNAME REGISTRY_PASSWORD
        exit 1
    fi

podman login registry1.dso.mil

# Pull Iron Bank images
podman pull registry1.dso.mil/ironbank/elastic/elasticsearch/elasticsearch:${TAG}
podman pull registry1.dso.mil/ironbank/elastic/kibana/kibana:${TAG}
#podman pull registry1.dso.mil/ironbank/elastic/elastic-agent/elastic-agent:${TAG}
podman pull registry1.dso.mil/ironbank/elastic/beats/elastic-agent:${TAG}

# Retag to match what install-elastic-stack.sh expects
podman tag registry1.dso.mil/ironbank/elastic/elasticsearch/elasticsearch:${TAG} docker.elastic.co/elasticsearch/elasticsearch:${TAG}
podman tag registry1.dso.mil/ironbank/elastic/kibana/kibana:${TAG} docker.elastic.co/kibana/kibana:${TAG}
#podman tag registry1.dso.mil/ironbank/elastic/elastic-agent/elastic-agent:${TAG} docker.elastic.co/elastic-agent/elastic-agent:${TAG}
podman tag registry1.dso.mil/ironbank/elastic/beats/elastic-agent:${TAG} docker.elastic.co/elastic-agent/elastic-agent:${TAG}


# Save tarballs for /root/container-images/ on the air-gapped RHEL 9 host
podman save docker.elastic.co/elasticsearch/elasticsearch:${TAG} | gzip > elasticsearch-${TAG}.tar.gz
podman save docker.elastic.co/kibana/kibana:${TAG} | gzip > kibana-${TAG}.tar.gz
podman save docker.elastic.co/elastic-agent/elastic-agent:${TAG} | gzip > elastic-agent-${TAG}.tar.gz

