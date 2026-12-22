#!/usr/bin/env bash
# Sends one full order through the multi-service OMS and checks it completes.
# Usage: ./smoke-test.sh [host]   (default host: localhost)
set -euo pipefail

HOST="${1:-localhost}"
ORDER_API="http://${HOST}:8082"
SHIPMENT_API="http://${HOST}:8083"
ID="smoke-$(date +%s)"

echo "1) Create order ${ID}"
curl -sS -o /dev/null -w "   HTTP %{http_code}\n" -X POST "${ORDER_API}/orders" \
  -H 'Content-Type: application/json' \
  -d "{\"id\":\"${ID}\",\"customerId\":\"c-1\",\"items\":[{\"sku\":\"Nike Air\",\"quantity\":1}]}"

echo "2) Wait until the shipment is booked"
SHIP_ID="${ID}:1"
for i in $(seq 1 30); do
  STATUS=$(curl -sS "${SHIPMENT_API}/shipments/${SHIP_ID}" 2>/dev/null | sed -n 's/.*"status":"\([a-z]*\)".*/\1/p' || true)
  [ "${STATUS}" = "booked" ] && break
  sleep 1
done
echo "   shipment ${SHIP_ID}: ${STATUS:-not found}"

echo "3) Carrier updates: dispatched, then delivered"
for S in dispatched delivered; do
  curl -sS -o /dev/null -w "   ${S}: HTTP %{http_code}\n" -X POST "${SHIPMENT_API}/shipments/${SHIP_ID}/status" \
    -H 'Content-Type: application/json' -d "{\"status\":\"${S}\"}"
  sleep 1
done

echo "4) Final order state"
sleep 2
curl -sS "${ORDER_API}/orders/${ID}"; echo
echo "5) Queue stats"
curl -sS "${ORDER_API}/orders/stats"; echo
