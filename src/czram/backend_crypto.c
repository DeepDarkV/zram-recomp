// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Crypto comp API backend: delegates to a crypto_alg of type
 * CRYPTO_ALG_TYPE_COMPRESS (e.g. qpace-lz4 registered by qpace_zram.ko).
 */

#include <linux/kernel.h>
#include <linux/err.h>
#include <linux/slab.h>
#include <linux/crypto.h>

#include "backend_crypto.h"

#define CRYPTO_BACKEND_NAME	"qpace-lz4"

static void crypto_release_params(struct zcomp_params *params)
{
}

static int crypto_setup_params(struct zcomp_params *params)
{
	return 0;
}

static int crypto_create(struct zcomp_params *params, struct zcomp_ctx *ctx)
{
	struct crypto_tfm *tfm;

	tfm = crypto_alloc_base(CRYPTO_BACKEND_NAME,
				CRYPTO_ALG_TYPE_COMPRESS,
				CRYPTO_ALG_TYPE_MASK);
	if (IS_ERR(tfm))
		return PTR_ERR(tfm);

	ctx->context = tfm;
	return 0;
}

static void crypto_destroy(struct zcomp_ctx *ctx)
{
	if (ctx->context)
		crypto_destroy_tfm(ctx->context, ctx->context);
	ctx->context = NULL;
}

static int crypto_compress(struct zcomp_params *params, struct zcomp_ctx *ctx,
			   struct zcomp_req *req)
{
	struct crypto_tfm *tfm = ctx->context;
	unsigned int dlen = req->dst_len;
	int ret;

	ret = crypto_comp_compress(__crypto_comp_cast(tfm),
				   req->src, req->src_len,
				   req->dst, &dlen);
	if (ret)
		return ret;
	req->dst_len = dlen;
	return 0;
}

static int crypto_decompress(struct zcomp_params *params,
			     struct zcomp_ctx *ctx, struct zcomp_req *req)
{
	struct crypto_tfm *tfm = ctx->context;
	unsigned int dlen = req->dst_len;
	int ret;

	ret = crypto_comp_decompress(__crypto_comp_cast(tfm),
				     req->src, req->src_len,
				     req->dst, &dlen);
	if (ret)
		return ret;
	req->dst_len = dlen;
	return 0;
}

const struct zcomp_ops backend_crypto = {
	.compress	= crypto_compress,
	.decompress	= crypto_decompress,
	.create_ctx	= crypto_create,
	.destroy_ctx	= crypto_destroy,
	.setup_params	= crypto_setup_params,
	.release_params	= crypto_release_params,
	.name		= CRYPTO_BACKEND_NAME,
};
