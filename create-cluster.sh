#!/bin/sh
set -e

NODES="redis-6380:6380 redis-6381:6381 redis-6382:6382 redis-6383:6383 redis-6384:6384 redis-6385:6385"

echo "Waiting for all Redis nodes to be ready..."
for node in $NODES; do
  host=$(echo $node | cut -d: -f1)
  port=$(echo $node | cut -d: -f2)
  until redis-cli -h $host -p $port ping 2>/dev/null | grep -q PONG; do
    echo "  $node not ready, retrying in 1s..."
    sleep 1
  done
  echo "  $node OK"
done

echo "Forming cluster..."
redis-cli --cluster create \
  redis-6380:6380 redis-6381:6381 redis-6382:6382 \
  redis-6383:6383 redis-6384:6384 redis-6385:6385 \
  --cluster-replicas 1 \
  --cluster-yes

echo "Cluster formed!"
redis-cli -h redis-6380 -p 6380 cluster info | grep cluster_state