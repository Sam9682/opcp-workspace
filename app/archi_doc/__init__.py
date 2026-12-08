"""Build Archi Doc feature: generate the OPCP architecture document.

Two generation modes, both fed by a file the user uploads from local disk:

- ``script``: runs ``docs/to_publish/scripts/build-architecture-document.sh
  --render`` against a collected result (``.tar.gz``) or a ``parameters.json``
  and the generic architecture ``.docx`` template.
- ``ai``: asks the selected AI provider to update the Word architecture
  template of the selected document type (``templates/``: OPCP Core, OPCP
  Core + CloudStore, OPCP Core + CloudStore + VCF) with the values found in
  the uploaded file.
"""
