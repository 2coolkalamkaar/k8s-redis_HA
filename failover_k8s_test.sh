#!/bin/bash

# Find current master IP
MASTER_HOST=$(kubectl exec redis-node-0 -c sentinel -- redis-cli -p 26379 sentinel get-master-addr-by-name mymaster | head -n 1)
echo "Current Master Host from Sentinel: $MASTER_HOST"

# Determine which pod has this hostname/IP
# In our setup, the host is like redis-node-0.redis-headless-svc...
# We can just extract the pod name
MASTER_POD=$(echo $MASTER_HOST | cut -d'.' -f1)
if [ -z "$MASTER_POD" ]; then
  MASTER_POD="redis-node-0"
fi
echo "Current Master Pod: $MASTER_POD"

echo "Deleting $MASTER_POD..."
START_TIME=$(date +%s.%N)
kubectl delete pod $MASTER_POD

echo "Waiting for failover to complete..."
while true; do
  NEW_MASTER_HOST=$(kubectl exec redis-node-1 -c sentinel -- redis-cli -p 26379 sentinel get-master-addr-by-name mymaster 2>/dev/null | head -n 1)
  if [ -n "$NEW_MASTER_HOST" ] && [ "$NEW_MASTER_HOST" != "$MASTER_HOST" ]; then
    END_TIME=$(date +%s.%N)
    break
  fi
  sleep 0.5
done

NEW_MASTER_POD=$(echo $NEW_MASTER_HOST | cut -d'.' -f1)
DURATION=$(awk "BEGIN {print $END_TIME - $START_TIME}")

echo "Failover successful!"
echo "New Master Host: $NEW_MASTER_HOST"
echo "New Master Pod: $NEW_MASTER_POD"
echo "Time taken for failover: ${DURATION} seconds"

echo "------------------------------------------------"
echo "Recent App Logs showing the disruption:"
kubectl logs -l app=redis-demo-app --tail=20
