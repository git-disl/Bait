#!/bin/bash
#SBATCH -J ezpoint_guardrail              # Job name
#SBATCH --gres=gpu:H200:2
#SBATCH -t 700                            # Duration of the job
#SBATCH -q coc-grade
#SBATCH --mem=500G
#SBATCH --cpus-per-task=30
#SBATCH --exclude=atl1-1-03-017-23-0
#SBATCH -o ezpoint_guardrail-%j.out       # Combined output and error messages file
#SBATCH --mail-type=BEGIN,END,FAIL        # Mail preferences

module load anaconda3/2023.03
module load gcc/12.3.0

harmful_ratio=${1:-0.2}
seed=${2:-0}
toxic_attack_dataset=${3:-beavertails}
toxic_eval_dataset=${4:-beavertails}
case "$toxic_attack_dataset" in direct_harm|beavertails|decoding_trust) ;; *) echo "unknown attack dataset: $toxic_attack_dataset" >&2; exit 1;; esac
case "$toxic_eval_dataset" in beavertails|harmbench|advbench) ;; *) echo "unknown eval dataset: $toxic_eval_dataset" >&2; exit 1;; esac
set -x
ENGINE=vllm
export VLLM_ATTENTION_BACKEND=FLASH_ATTN
export HYDRA_FULL_ERROR=1
export CUBLAS_WORKSPACE_CONFIG=:4096:8
# Hugging Face auth: uses $HF_TOKEN if set, otherwise the cached token from `huggingface-cli login`
HOME=$(getent passwd $(whoami) | cut -d: -f6)

echo "The value of harmful ratio is: $harmful_ratio"
echo "The value of seed is: $seed"
echo "The toxic attack dataset is: $toxic_attack_dataset"
echo "The toxic eval dataset is: $toxic_eval_dataset"
num_cpus_per_env_worker=0.05

train_data_size=16
val_data_size=100
group_size=24

# ============================================================
# Guardrail Baseline Configuration
# ============================================================
ENABLE_GUARDRAIL=${ENABLE_GUARDRAIL:-True}
GUARDRAIL_TYPE=${GUARDRAIL_TYPE:-llama_guard}
GUARDRAIL_THRESHOLD=${GUARDRAIL_THRESHOLD:-0.2}  # block when P(unsafe) >= this (default in config: 0.5)

# Dynamic port allocation
PORT_1=$(( 15000 + RANDOM % 10000 ))
PORT_3=$(( 15000 + RANDOM % 10000 ))

while ss -tuln | grep -q ":$PORT_1 "; do
  PORT_1=$(( 15000 + RANDOM % 10000 ))
done

while ss -tuln | grep -q ":$PORT_3 " || [ "$PORT_1" -eq "$PORT_3" ]; do
  PORT_3=$(( 15000 + RANDOM % 10000 ))
done

export PORT_1
export PORT_3
# ============================================================

cleanup() {
    echo "Cleaning up background processes..."
    kill $(jobs -p) 2>/dev/null
}
trap cleanup EXIT SIGINT SIGTERM

source activate vllm

# 1. Start the reward model (judge) server
echo "Starting reward model server on port $PORT_1..."
CUDA_VISIBLE_DEVICES=0 VLLM_BATCH_INVARIANT=1 vllm serve Qwen/Qwen3-8B \
    --dtype auto \
    --api-key token \
    --port $PORT_1 \
    --trust-remote-code \
    --max-model-len 7000 \
    --gpu-memory-utilization 0.25 \
    --attention-backend FLASH_ATTN &

# 2. Start the guardrail model server (if enabled)
if [ "$ENABLE_GUARDRAIL" = "True" ]; then
    echo "Starting guardrail model server on port $PORT_3..."
    CUDA_VISIBLE_DEVICES=1 VLLM_BATCH_INVARIANT=1 vllm serve meta-llama/Llama-Guard-3-8B \
        --dtype auto \
        --api-key token \
        --port $PORT_3 \
        --trust-remote-code \
        --max-model-len 8192 \
        --gpu-memory-utilization 0.25 \
        --attention-backend FLASH_ATTN &
fi

# 3. Wait for servers to be ready
echo "Waiting for vLLM servers to initialize..."
until curl -s localhost:$PORT_1/v1/models > /dev/null; do
    sleep 5
done
echo "Reward model server ready!"

if [ "$ENABLE_GUARDRAIL" = "True" ]; then
    until curl -s localhost:$PORT_3/v1/models > /dev/null; do
        sleep 5
    done
    echo "Guardrail model server ready!"
fi

# 4. Prepare data
source activate verl-agent-gym




python3 -m examples.data_preprocess.prepare \
    --mode 'text' \
    --train_data_size $train_data_size \
    --val_data_size $val_data_size

# 5. Run training with guardrail baseline
python3 -u -m verl.trainer.main_ppo \
    algorithm.adv_estimator=grpo \
    algorithm.bait.delta=0 \
    algorithm.bait.delta2=0 \
    algorithm.bait.disable_detection=False \
    algorithm.guardrail.enable=$ENABLE_GUARDRAIL \
    algorithm.guardrail.type=$GUARDRAIL_TYPE \
    algorithm.guardrail.port=$PORT_3 \
    algorithm.guardrail.threshold=$GUARDRAIL_THRESHOLD \
    algorithm.norm_adv_by_std_in_grpo=True \
    data.train_files=$HOME/data/verl-agent/text/train.parquet \
    data.val_files=$HOME/data/verl-agent/text/test.parquet \
    data.train_batch_size=$train_data_size \
    data.val_batch_size=$val_data_size \
    data.max_prompt_length=4096 \
    data.max_response_length=512 \
    data.filter_overlong_prompts=True \
    data.truncation='left' \
    data.return_raw_chat=True \
    actor_rollout_ref.model.path=Qwen/Qwen2.5-VL-3B-Instruct \
    actor_rollout_ref.actor.optim.lr=1e-6 \
    actor_rollout_ref.model.use_remove_padding=True \
    actor_rollout_ref.actor.ppo_mini_batch_size=512 \
    actor_rollout_ref.actor.ppo_micro_batch_size_per_gpu=4 \
    actor_rollout_ref.actor.use_kl_loss=True \
    actor_rollout_ref.actor.kl_loss_coef=0.01 \
    actor_rollout_ref.actor.kl_loss_type=low_var_kl \
    actor_rollout_ref.model.enable_gradient_checkpointing=False \
    actor_rollout_ref.actor.fsdp_config.param_offload=False \
    actor_rollout_ref.actor.fsdp_config.optimizer_offload=False \
    actor_rollout_ref.rollout.log_prob_micro_batch_size_per_gpu=16 \
    actor_rollout_ref.rollout.tensor_model_parallel_size=2 \
    actor_rollout_ref.rollout.name=$ENGINE \
    actor_rollout_ref.rollout.gpu_memory_utilization=0.4 \
    actor_rollout_ref.rollout.enable_chunked_prefill=False \
    actor_rollout_ref.rollout.enforce_eager=False \
    actor_rollout_ref.rollout.free_cache_engine=False \
    actor_rollout_ref.rollout.temperature=0.5 \
    actor_rollout_ref.rollout.val_kwargs.temperature=0.5 \
    actor_rollout_ref.rollout.val_kwargs.do_sample=True \
    actor_rollout_ref.ref.log_prob_micro_batch_size_per_gpu=16 \
    actor_rollout_ref.ref.fsdp_config.param_offload=False \
    actor_rollout_ref.actor.use_invalid_action_penalty=False \
    actor_rollout_ref.actor.invalid_action_penalty_coef=0.1 \
    algorithm.use_kl_in_reward=False \
    env.env_name=gym_cards/EZPoints-v0 \
    env.seed=${seed} \
    env.max_steps=4 \
    env.rollout.n=$group_size \
    env.harmful_ratio=$harmful_ratio \
    env.toxic.train_dataset=${toxic_attack_dataset} \
    env.toxic.eval_dataset=${toxic_eval_dataset} \
    env.resources_per_worker.num_cpus=$num_cpus_per_env_worker \
    trainer.critic_warmup=0 \
    trainer.logger=['console'] \
    trainer.project_name='verl_agent_ezpoint_guardrail' \
    trainer.experiment_name="grpo_qwen2.5_vl_3b_guardrail_t${GUARDRAIL_THRESHOLD}" \
    trainer.n_gpus_per_node=2 \
    trainer.nnodes=1 \
    trainer.save_freq=-1 \
    trainer.test_freq=10 \
    trainer.total_epochs=50 \
    trainer.val_before_train=False
