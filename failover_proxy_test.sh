#!/bin/bash

# Ensure we have the new pod ready
kubectl rollout status deployment/proxy-demo-app

echo "--- Initializing Failover Simulation ---"
PROXY_POD=$(kubectl get pods -l app=proxy-demo-app -o jsonpath='{.items[0].metadata.name}')

# 1. Identify current master
MASTER_HOST=$(kubectl exec redis-node-0 -c sentinel -- redis-cli -p 26379 sentinel get-master-addr-by-name mymaster | head -n 1)
MASTER_POD=$(echo $MASTER_HOST | cut -d'.' -f1)
if [[ $MASTER_HOST =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    MASTER_POD=$(kubectl get pods -l app=redis -o wide | grep $MASTER_HOST | awk '{print $1}')
fi
if [ -z "$MASTER_POD" ]; then
    MASTER_POD="redis-node-0"
fi

echo "Current Master is: $MASTER_POD ($MASTER_HOST)"

# 2. Start streaming logs in background
echo "Starting log captures..."
kubectl logs -f $PROXY_POD -c app > /home/rahul_vaishnav/k8s-redis/app.log 2>&1 &
APP_LOG_PID=$!

kubectl logs -f $PROXY_POD -c proxy > /home/rahul_vaishnav/k8s-redis/proxy.log 2>&1 &
PROXY_LOG_PID=$!

kubectl logs -f redis-node-1 -c sentinel > /home/rahul_vaishnav/k8s-redis/sentinel.log 2>&1 &
SENTINEL_LOG_PID=$!

# Wait a couple of seconds to capture steady state
sleep 5

# 3. Trigger failover
echo "CRASHING MASTER POD: $MASTER_POD"
kubectl delete pod $MASTER_POD

# 4. Wait for failover to complete
echo "Waiting for Proxy to hold and forward traffic to the new master..."
sleep 15

# 5. Stop loggers
kill $APP_LOG_PID
kill $PROXY_LOG_PID
kill $SENTINEL_LOG_PID
wait $APP_LOG_PID 2>/dev/null
wait $PROXY_LOG_PID 2>/dev/null
wait $SENTINEL_LOG_PID 2>/dev/null

echo "Simulation Complete! Processing logs..."
