SSH_KEY := ./wg-k8s.pem

.PHONY: ssh-cp ssh-w1 ssh-w2

ssh-cp:
	ssh -i $(SSH_KEY) ubuntu@$$(terraform output -json nodes | jq -r '.cp.public_ip')

ssh-w1:
	ssh -i $(SSH_KEY) ubuntu@$$(terraform output -json nodes | jq -r '.w1.public_ip')

ssh-w2:
	ssh -i $(SSH_KEY) ubuntu@$$(terraform output -json nodes | jq -r '.w2.public_ip')
