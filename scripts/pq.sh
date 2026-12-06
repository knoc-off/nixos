#!/usr/bin/env bash
git fetch origin pq-secrets && bash <(git show FETCH_HEAD:scripts/pq-age-key.sh)
