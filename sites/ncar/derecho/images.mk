# images.mk -- derecho's image sets, for sif/Makefile.
#
# Written from sites/ncar.yaml + sites/ncar/derecho.yaml.  Do not edit: the next
# `hpcrun/sitegen derecho --write` overwrites it, and hpcrun/tests/test_bench.sh
# fails while it is stale.  Change the YAML instead.
#
# Included by sif/Makefile, so `make derecho` builds the set below.

HPCRUN_CLUSTERS += derecho
derecho_site := ncar

derecho_images := leap-oneapi-mpich.sif \
    leap-gcc14-mpich.sif \
    leap-nvhpc-mpich.sif \
    leap-aocc-mpich.sif \
    leap-gcc16-mpich.sif \
    leap-oneapi-openmpi.sif \
    leap-gcc14-openmpi.sif \
    leap-nvhpc-openmpi.sif \
    leap-aocc-openmpi.sif \
    leap-nvhpc-mpich-cuda.sif \
    leap-nvhpc-openmpi-cuda.sif
derecho_blas_images := leap-oneapi-mpich-blas-znver3.sif \
    leap-gcc14-mpich-blas-znver3.sif \
    leap-nvhpc-mpich-blas-znver3.sif \
    leap-oneapi-openmpi-blas-znver3.sif \
    leap-gcc14-openmpi-blas-znver3.sif \
    leap-nvhpc-openmpi-blas-znver3.sif
derecho_heffte_images := leap-oneapi-mpich-heffte-znver3.sif \
    leap-gcc14-mpich-heffte-znver3.sif \
    leap-nvhpc-mpich-heffte-znver3.sif \
    leap-oneapi-openmpi-heffte-znver3.sif \
    leap-gcc14-openmpi-heffte-znver3.sif \
    leap-nvhpc-openmpi-heffte-znver3.sif
derecho_hpcg_images := leap-oneapi-mpich-hpcg-znver3.sif \
    leap-gcc14-mpich-hpcg-znver3.sif \
    leap-nvhpc-mpich-hpcg-znver3.sif \
    leap-oneapi-openmpi-hpcg-znver3.sif \
    leap-gcc14-openmpi-hpcg-znver3.sif \
    leap-nvhpc-openmpi-hpcg-znver3.sif
derecho_hpl_images := leap-oneapi-mpich-hpl-znver3.sif \
    leap-gcc14-mpich-hpl-znver3.sif \
    leap-nvhpc-mpich-hpl-znver3.sif \
    leap-oneapi-openmpi-hpl-znver3.sif \
    leap-gcc14-openmpi-hpl-znver3.sif \
    leap-nvhpc-openmpi-hpl-znver3.sif
derecho_nvhpl_images := leap-nvhpc-mpich-cuda-nvhpl.sif \
    leap-nvhpc-openmpi-cuda-nvhpl.sif
derecho_nvstream_images := leap-nvhpc-mpich-cuda-nvstream.sif \
    leap-nvhpc-openmpi-cuda-nvstream.sif
derecho_stream_images := leap-oneapi-mpich-stream-znver3.sif \
    leap-gcc14-mpich-stream-znver3.sif \
    leap-nvhpc-mpich-stream-znver3.sif \
    leap-aocc-mpich-stream-znver3.sif \
    leap-gcc16-mpich-stream-znver3.sif \
    leap-oneapi-openmpi-stream-znver3.sif \
    leap-gcc14-openmpi-stream-znver3.sif \
    leap-nvhpc-openmpi-stream-znver3.sif \
    leap-aocc-openmpi-stream-znver3.sif
cluster_images += $(derecho_images) $(derecho_blas_images) $(derecho_heffte_images) $(derecho_hpcg_images) $(derecho_hpl_images) $(derecho_nvhpl_images) $(derecho_nvstream_images) $(derecho_stream_images)
app_images += $(derecho_blas_images) $(derecho_heffte_images) $(derecho_hpcg_images) $(derecho_hpl_images) $(derecho_nvhpl_images) $(derecho_nvstream_images) $(derecho_stream_images)

derecho: $(derecho_images)
echo-derecho:
	@echo "$(derecho_images)"
derecho-blas: $(derecho_blas_images)
echo-derecho-blas:
	@echo "$(derecho_blas_images)"
derecho-heffte: $(derecho_heffte_images)
echo-derecho-heffte:
	@echo "$(derecho_heffte_images)"
derecho-hpcg: $(derecho_hpcg_images)
echo-derecho-hpcg:
	@echo "$(derecho_hpcg_images)"
derecho-hpl: $(derecho_hpl_images)
echo-derecho-hpl:
	@echo "$(derecho_hpl_images)"
derecho-nvhpl: $(derecho_nvhpl_images)
echo-derecho-nvhpl:
	@echo "$(derecho_nvhpl_images)"
derecho-nvstream: $(derecho_nvstream_images)
echo-derecho-nvstream:
	@echo "$(derecho_nvstream_images)"
derecho-stream: $(derecho_stream_images)
echo-derecho-stream:
	@echo "$(derecho_stream_images)"
.PHONY: derecho derecho-blas derecho-heffte derecho-hpcg derecho-hpl derecho-nvhpl derecho-nvstream derecho-stream echo-derecho echo-derecho-blas echo-derecho-heffte echo-derecho-hpcg echo-derecho-hpl echo-derecho-nvhpl echo-derecho-nvstream echo-derecho-stream
